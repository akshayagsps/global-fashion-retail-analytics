"""Bulk-load the course CSVs into a local DuckDB database."""

import argparse
from contextlib import contextmanager
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import duckdb


FILE_NAMES = ["customers.csv", "discounts.csv", "products.csv", "stores.csv", "transactions.csv"]
FX_SOURCE = "https://www.federalreserve.gov/releases/g5a/20260105/"


@contextmanager
def csv_folder(source):
    """Read the five analytical CSVs from a directory or exact ZIP members."""
    if source.is_dir():
        yield source
        return

    with TemporaryDirectory(prefix="fashion_csv_") as directory, ZipFile(source) as archive:
        folder = Path(directory)
        for name in FILE_NAMES:
            matches = [entry for entry in archive.namelist() if Path(entry).name == name]
            if len(matches) != 1:
                raise ValueError(f"Expected one {name} in {source.name}, found {len(matches)}.")
            with archive.open(matches[0]) as input_file, (folder / name).open("wb") as output_file:
                shutil.copyfileobj(input_file, output_file)
        yield folder


def build_database(connection, folder):
    # The course loader's file-to-table pattern is adapted for bulk SELECTs.
    # Explicit projection keeps names, contact details and birth dates out of the database.
    transforms = {
        "customers": """
            SELECT "Customer ID"::INTEGER AS customer_id,
                   COALESCE(english_country(trim("Country")), 'Unknown') AS customer_country,
                   COALESCE(NULLIF(trim("City"), ''), 'Unknown') AS customer_city
        """,
        "products": """
            SELECT "Product ID"::INTEGER AS product_id,
                   COALESCE(NULLIF(trim("Category"), ''), 'Unknown') AS category,
                   COALESCE(NULLIF(trim("Sub Category"), ''), 'Unknown') AS subcategory,
                   COALESCE(NULLIF(trim("Description EN"), ''), 'Product') AS product_name,
                   TRY_CAST("Production Cost" AS DECIMAL(14,4)) AS source_production_cost
        """,
        "stores": """
            SELECT "Store ID"::INTEGER AS store_id,
                   english_country(trim("Country")) AS store_country,
                   trim("City") AS store_city,
                   trim("Store Name") AS store_name,
                   CAST("Latitude" AS DOUBLE) AS store_latitude,
                   CAST("Longitude" AS DOUBLE) AS store_longitude
        """,
        "discounts": """
            SELECT "Start"::DATE AS start_date,
                   "End"::DATE AS end_date,
                   "Discont"::DECIMAL(7,4) AS discount_pct,
                   trim("Description") AS campaign_name,
                   NULLIF(trim("Category"), '') AS category,
                   NULLIF(trim("Sub Category"), '') AS subcategory
        """,
        "transactions": """
            SELECT "Invoice ID" AS invoice_id,
                   "Line"::INTEGER AS line_id,
                   "Customer ID"::INTEGER AS customer_id,
                   "Product ID"::INTEGER AS product_id,
                   CAST("Date" AS TIMESTAMP) AS transaction_timestamp,
                   CAST("Date" AS DATE) AS transaction_date,
                   "Store ID"::INTEGER AS store_id,
                   "Payment Method" AS payment_method,
                   "Transaction Type" AS transaction_type,
                   "Currency" AS currency,
                   "Unit Price"::DECIMAL(14,4) AS unit_price_local,
                   "Quantity"::INTEGER AS units,
                   "Discount"::DECIMAL(7,4) AS discount_pct,
                   "Line Total"::DECIMAL(14,4) AS line_amount_local
        """,
    }

    connection.execute("""
        CREATE OR REPLACE MACRO english_country(label) AS
            CASE label
                WHEN '中国' THEN 'China'
                WHEN 'Deutschland' THEN 'Germany'
                WHEN 'España' THEN 'Spain'
                ELSE label
            END
    """)
    for table, select_columns in transforms.items():
        table_kind = "TEMP TABLE" if table == "transactions" else "TABLE"
        connection.execute(
            f"CREATE OR REPLACE {table_kind} {table} AS "
            f"{select_columns} FROM read_csv_auto(?, all_varchar=true, sample_size=20480)",
            [str(folder / f"{table}.csv")],
        )
        print(f"Loaded {table}", flush=True)

    # The rates are USD per local currency unit. The CNY quote is inverted.
    connection.execute("""
        CREATE OR REPLACE TABLE currency_rates AS
        SELECT currency, usd_per_unit::DECIMAL(16,10) AS usd_per_unit
        FROM (VALUES ('USD', 1.0), ('EUR', 1.0820), ('GBP', 1.2781), ('CNY', 1 / 7.1957))
             AS rates(currency, usd_per_unit)
    """)
    for table, key in [("customers", "customer_id"), ("products", "product_id"), ("stores", "store_id")]:
        valid = connection.execute(f"SELECT count(*) = count(DISTINCT {key}) FROM {table}").fetchone()[0]
        if not valid:
            raise ValueError(f"{table}.{key} must be non-null and unique.")

    invalid_transactions = connection.execute("""
        SELECT count(*)
        FROM transactions t
        LEFT JOIN currency_rates f USING (currency)
        LEFT JOIN customers c USING (customer_id)
        LEFT JOIN products p USING (product_id)
        LEFT JOIN stores s USING (store_id)
        WHERE f.currency IS NULL OR c.customer_id IS NULL OR p.product_id IS NULL OR s.store_id IS NULL
           OR t.invoice_id IS NULL OR t.transaction_date IS NULL OR t.payment_method IS NULL
           OR t.transaction_type IS NULL OR t.transaction_type NOT IN ('Sale', 'Return')
           OR t.units IS NULL OR t.units <= 0 OR t.unit_price_local IS NULL
           OR t.discount_pct IS NULL OR t.discount_pct NOT BETWEEN 0 AND 1
           OR t.line_amount_local IS NULL
           OR (t.transaction_type = 'Sale' AND t.line_amount_local <= 0)
           OR (t.transaction_type = 'Return' AND t.line_amount_local >= 0)
    """).fetchone()[0]
    if invalid_transactions:
        raise ValueError(f"{invalid_transactions:,} rows failed the invoice, foreign key or amount checks.")

    connection.execute("""
        CREATE OR REPLACE TABLE retail_campaign_calendar AS
        WITH dates AS (
            SELECT day::DATE AS transaction_date
            FROM generate_series(
                (SELECT min(transaction_date) FROM transactions),
                (SELECT max(transaction_date) FROM transactions),
                INTERVAL '1 day'
            ) AS calendar(day)
        ),
        categories AS (
            SELECT DISTINCT category, subcategory FROM products
        ),
        classified AS (
            SELECT d.transaction_date, p.category, p.subcategory, EXISTS (
                SELECT 1 FROM discounts c
                WHERE d.transaction_date BETWEEN c.start_date AND c.end_date
                  AND (c.category IS NULL OR c.category = p.category)
                  AND (c.subcategory IS NULL OR c.subcategory = p.subcategory)
            ) AS campaign_active
            FROM dates d CROSS JOIN categories p
        ),
        nearest AS (
            SELECT *,
                max(transaction_date) FILTER (WHERE campaign_active) OVER (
                    PARTITION BY category, subcategory ORDER BY transaction_date
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                ) AS last_active,
                min(transaction_date) FILTER (WHERE campaign_active) OVER (
                    PARTITION BY category, subcategory ORDER BY transaction_date
                    ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING
                ) AS next_active
            FROM classified
        )
        SELECT transaction_date, category, subcategory, campaign_active,
               CASE
                   WHEN campaign_active THEN 'During campaign'
                   WHEN next_active - transaction_date <= 14
                    AND (last_active IS NULL OR next_active - transaction_date <= transaction_date - last_active)
                       THEN '14 days before'
                   WHEN transaction_date - last_active <= 14 THEN '14 days after'
                   ELSE 'Other dates'
               END AS promo_phase
        FROM nearest
    """)
    print("Built campaign calendar", flush=True)

    connection.execute("""
        CREATE TEMP TABLE invoice_keys AS
        SELECT invoice_id, transaction_date,
               row_number() OVER (ORDER BY hash(invoice_id, transaction_date), invoice_id, transaction_date)::INTEGER
                   AS basket_key
        FROM (SELECT DISTINCT invoice_id, transaction_date FROM transactions)
    """)
    connection.execute("""
        CREATE TEMP TABLE customer_keys AS
        SELECT customer_id,
               row_number() OVER (ORDER BY hash(customer_id), customer_id)::INTEGER AS customer_key,
               first_sale_date
        FROM (
            SELECT customer_id, min(transaction_date) FILTER (WHERE transaction_type = 'Sale') AS first_sale_date
            FROM transactions GROUP BY customer_id
        )
    """)
    print("Prepared basket keys and first purchase dates", flush=True)

    connection.execute("""
        CREATE OR REPLACE TABLE retail_lines AS
        WITH joined AS (
            SELECT t.*, i.basket_key, k.customer_key, k.first_sale_date,
                   c.customer_country, c.customer_city,
                   p.category, p.subcategory, p.product_name,
                   s.store_country, s.store_city, s.store_name, s.store_latitude, s.store_longitude,
                   m.campaign_active, m.promo_phase,
                   round(t.unit_price_local * f.usd_per_unit, 6)::DECIMAL(20,6) AS unit_price_usd,
                   round(t.line_amount_local * f.usd_per_unit, 6)::DECIMAL(20,6) AS line_amount_usd
            FROM transactions t
            JOIN invoice_keys i USING (invoice_id, transaction_date)
            JOIN customer_keys k USING (customer_id)
            JOIN customers c USING (customer_id)
            JOIN products p USING (product_id)
            JOIN stores s USING (store_id)
            JOIN currency_rates f USING (currency)
            JOIN retail_campaign_calendar m
              ON m.transaction_date = t.transaction_date
             AND m.category = p.category
             AND m.subcategory = p.subcategory
        )
        SELECT *,
               date_trunc('month', transaction_date)::DATE AS transaction_month,
               date_trunc('month', first_sale_date)::DATE AS customer_first_sale_month,
               transaction_type = 'Sale' AS sale_flag,
               transaction_type = 'Return' AS return_flag,
               discount_pct > 0 AS has_discount,
               CASE
                   WHEN unit_price_usd < 25 THEN 'Under $25'
                   WHEN unit_price_usd < 50 THEN '$25–<$50'
                   WHEN unit_price_usd < 75 THEN '$50–<$75'
                   WHEN unit_price_usd < 100 THEN '$75–<$100'
                   ELSE '$100+'
               END AS price_band
        FROM joined
    """)
    before, after = connection.execute(
        "SELECT (SELECT count(*) FROM transactions), (SELECT count(*) FROM retail_lines)"
    ).fetchone()
    if before != after:
        raise ValueError(f"A join changed the transaction line count from {before:,} to {after:,}.")
    print(f"Built retail_lines with {after:,} source records", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True, help="Original course ZIP or extracted CSV folder")
    parser.add_argument("--database", type=Path, default=Path("retail.duckdb"), help="Output DuckDB database")
    args = parser.parse_args()

    args.database.parent.mkdir(parents=True, exist_ok=True)
    with csv_folder(args.source.expanduser()) as folder, duckdb.connect(str(args.database)) as connection:
        connection.execute("SET threads = 6")
        connection.execute("BEGIN TRANSACTION")
        try:
            build_database(connection, folder)
        except Exception:
            connection.execute("ROLLBACK")
            raise
        connection.execute("COMMIT")


if __name__ == "__main__":
    main()
