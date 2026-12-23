-- Q1. Where do customers live, and what is their average purchase value?
-- Use home geography from the customer dimension. Report the registered base
-- and distinct customers who bought during the observed period.
WITH customer_registry AS (
    SELECT
        COALESCE(NULLIF(TRIM(customer_country), ''), 'Unknown') AS home_country,
        COALESCE(NULLIF(TRIM(customer_city), ''), 'Unknown') AS home_city,
        customer_id
    FROM customers
),
registered_by_geography AS (
    SELECT
        CASE WHEN GROUPING(home_city) = 1 THEN 'Country' ELSE 'City' END AS geographic_level,
        home_country AS customer_country,
        home_city AS customer_city,
        COUNT(DISTINCT customer_id) AS registered_customers
    FROM customer_registry
    GROUP BY GROUPING SETS ((home_country), (home_country, home_city))
),
sales AS (
    SELECT
        COALESCE(NULLIF(TRIM(customer_country), ''), 'Unknown') AS home_country,
        COALESCE(NULLIF(TRIM(customer_city), ''), 'Unknown') AS home_city,
        customer_id,
        basket_key,
        line_amount_usd
    FROM retail_lines
    WHERE sale_flag AND customer_id IS NOT NULL
),
purchases_by_geography AS (
    SELECT
        CASE WHEN GROUPING(home_city) = 1 THEN 'Country' ELSE 'City' END AS geographic_level,
        home_country AS customer_country,
        home_city AS customer_city,
        COUNT(DISTINCT customer_id) AS unique_customers,
        COUNT(DISTINCT basket_key) AS purchase_baskets,
        SUM(line_amount_usd) AS sales_revenue_usd
    FROM sales
    GROUP BY GROUPING SETS ((home_country), (home_country, home_city))
),
geography AS (
    SELECT
        COALESCE(registry.geographic_level, purchases.geographic_level) AS geographic_level,
        COALESCE(registry.customer_country, purchases.customer_country) AS customer_country,
        COALESCE(registry.customer_city, purchases.customer_city) AS customer_city,
        COALESCE(purchases.unique_customers, 0) AS unique_customers,
        COALESCE(purchases.purchase_baskets, 0) AS purchase_baskets,
        COALESCE(purchases.sales_revenue_usd, 0) AS sales_revenue_usd,
        ROUND(purchases.sales_revenue_usd / NULLIF(purchases.purchase_baskets, 0), 2) AS avg_purchase_value_usd,
        ROUND(purchases.sales_revenue_usd / NULLIF(purchases.unique_customers, 0), 2) AS avg_customer_spend_usd,
        COALESCE(registry.registered_customers, 0) AS registered_customers
    FROM registered_by_geography AS registry
    FULL JOIN purchases_by_geography AS purchases
      ON registry.geographic_level = purchases.geographic_level
     AND registry.customer_country = purchases.customer_country
     AND registry.customer_city IS NOT DISTINCT FROM purchases.customer_city
)
SELECT * FROM geography
ORDER BY customer_country, CASE geographic_level WHEN 'Country' THEN 0 ELSE 1 END,
    unique_customers DESC, customer_city;

-- Q2. What proportion of invoices were returns each month?
-- An event is one invoice ID and posting date, regardless of its line count.
-- Return share is return events divided by all sale and return events in that month.
-- This event share does not track the eventual return of a purchase cohort.
WITH coverage AS (
    SELECT MIN(transaction_date) AS first_date, MAX(transaction_date) AS last_date
    FROM retail_lines
),
months AS (
    SELECT
        month_start::DATE AS month,
        first_date > month_start OR last_date < LAST_DAY(month_start) AS partial_month
    FROM coverage
    CROSS JOIN LATERAL GENERATE_SERIES(
        DATE_TRUNC('month', first_date),
        DATE_TRUNC('month', last_date),
        INTERVAL 1 MONTH
    ) AS series(month_start)
),
event_counts AS (
    SELECT
        transaction_month,
        COUNT(DISTINCT basket_key) FILTER (WHERE sale_flag) AS sale_transactions,
        COUNT(DISTINCT basket_key) FILTER (WHERE return_flag) AS return_transactions,
        COUNT(DISTINCT basket_key) FILTER (WHERE sale_flag OR return_flag) AS total_transactions
    FROM retail_lines
    GROUP BY transaction_month
),
monthly_rates AS (
    SELECT
        months.month AS transaction_month,
        months.partial_month,
        COALESCE(event_counts.sale_transactions, 0) AS sale_transactions,
        COALESCE(event_counts.return_transactions, 0) AS return_transactions,
        COALESCE(event_counts.total_transactions, 0) AS total_transactions,
        100.0 * event_counts.return_transactions / NULLIF(event_counts.total_transactions, 0)
            AS return_rate_pct
    FROM months
    LEFT JOIN event_counts ON months.month = event_counts.transaction_month
),
monthly_comparison AS (
    SELECT
        *,
        LAG(return_rate_pct) OVER (ORDER BY transaction_month) AS previous_month_return_rate_pct
    FROM monthly_rates
)
SELECT
    transaction_month,
    partial_month,
    sale_transactions,
    return_transactions,
    total_transactions,
    ROUND(return_rate_pct, 4) AS return_rate_pct,
    ROUND(previous_month_return_rate_pct, 4) AS previous_month_return_rate_pct,
    ROUND(return_rate_pct - previous_month_return_rate_pct, 4) AS change_pp
FROM monthly_comparison
ORDER BY transaction_month;

-- Q3. Which categories contribute most to overall sales?
-- Gross sales here means revenue on sales after discounts, before refunds.
-- Net revenue adds signed returns. Report net share and gross sales share separately.
WITH category_totals AS (
    SELECT
        category,
        COALESCE(SUM(line_amount_usd) FILTER (WHERE sale_flag), 0) AS gross_sales_usd,
        COALESCE(-SUM(line_amount_usd) FILTER (WHERE return_flag), 0) AS refunds_usd,
        SUM(line_amount_usd) AS net_revenue_usd,
        COUNT(DISTINCT basket_key) FILTER (WHERE sale_flag) AS sale_baskets
    FROM retail_lines
    GROUP BY category
)
SELECT
    DENSE_RANK() OVER (ORDER BY net_revenue_usd DESC) AS revenue_rank,
    category,
    gross_sales_usd,
    refunds_usd,
    net_revenue_usd,
    ROUND(100.0 * net_revenue_usd / NULLIF(SUM(net_revenue_usd) OVER (), 0), 4)
        AS net_revenue_share_pct,
    ROUND(100.0 * gross_sales_usd / NULLIF(SUM(gross_sales_usd) OVER (), 0), 4)
        AS share_of_gross_sales_pct,
    sale_baskets
FROM category_totals
ORDER BY revenue_rank, category;

-- Q4. How do payment methods compare on sales volume and basket value?
-- Group sale items to the invoice level before averaging, because repeated
-- invoice totals would otherwise overweight multi-item baskets.
WITH baskets AS (
    SELECT
        basket_key,
        payment_method,
        SUM(units) AS basket_units,
        SUM(line_amount_usd) AS basket_value_usd
    FROM retail_lines
    WHERE sale_flag
    GROUP BY basket_key, payment_method
),
by_method AS (
    SELECT
        payment_method,
        COUNT(*) AS sale_baskets,
        SUM(basket_units) AS items_sold,
        SUM(basket_value_usd) AS sales_revenue_usd,
        AVG(basket_value_usd) AS avg_basket_value_usd
    FROM baskets
    GROUP BY payment_method
)
SELECT
    payment_method,
    sale_baskets,
    items_sold,
    sales_revenue_usd,
    ROUND(avg_basket_value_usd, 2) AS avg_basket_value_usd,
    ROUND(100.0 * sale_baskets / NULLIF(SUM(sale_baskets) OVER (), 0), 4) AS basket_share_pct
FROM by_method
ORDER BY sale_baskets DESC, payment_method;

-- Q5. How do sales during applicable campaign periods compare with other days?
-- Campaign period follows the discount calendar for each category/subcategory.
-- "All product groups" shows totals. "Comparable product groups" restricts the
-- rate comparison to groups with both in-campaign and out-of-campaign days.
-- Exposure is one product group × calendar day, including days without sales.
-- The rate difference is descriptive and may reflect seasonality and product mix.
WITH exposure_eligibility AS (
    SELECT
        category,
        subcategory,
        COUNT(*) FILTER (WHERE campaign_active) > 0
            AND COUNT(*) FILTER (WHERE NOT campaign_active) > 0 AS comparable
    FROM retail_campaign_calendar
    GROUP BY category, subcategory
),
analysis_scopes AS (
    SELECT *
    FROM (VALUES ('All product groups', FALSE), ('Comparable product groups', TRUE))
        AS settings(exposure_scope, comparable_only)
),
exposure_counts AS (
    SELECT
        settings.exposure_scope,
        CASE WHEN GROUPING(calendar.category) = 1 THEN 'Overall' ELSE 'Category' END AS reporting_level,
        calendar.category,
        calendar.campaign_active,
        COUNT(*) AS eligible_product_group_days
    FROM retail_campaign_calendar AS calendar
    JOIN exposure_eligibility AS eligibility
      ON calendar.category IS NOT DISTINCT FROM eligibility.category
     AND calendar.subcategory IS NOT DISTINCT FROM eligibility.subcategory
    CROSS JOIN analysis_scopes AS settings
    WHERE NOT settings.comparable_only OR eligibility.comparable
    GROUP BY GROUPING SETS (
        (settings.exposure_scope, calendar.campaign_active),
        (settings.exposure_scope, calendar.campaign_active, calendar.category)
    )
),
activity_totals AS (
    SELECT
        settings.exposure_scope,
        CASE WHEN GROUPING(lines.category) = 1 THEN 'Overall' ELSE 'Category' END AS reporting_level,
        lines.category,
        lines.campaign_active,
        COUNT(DISTINCT lines.basket_key) FILTER (WHERE lines.sale_flag) AS sale_baskets,
        COALESCE(SUM(lines.units) FILTER (WHERE lines.sale_flag), 0) AS sold_units,
        COALESCE(SUM(lines.line_amount_usd) FILTER (WHERE lines.sale_flag), 0) AS sales_revenue_usd,
        COALESCE(SUM(lines.line_amount_usd) FILTER (WHERE lines.sale_flag AND lines.has_discount), 0)
            AS discounted_sales_revenue_usd,
        SUM(lines.line_amount_usd) AS net_revenue_usd
    FROM retail_lines AS lines
    JOIN exposure_eligibility AS eligibility
      ON lines.category IS NOT DISTINCT FROM eligibility.category
     AND lines.subcategory IS NOT DISTINCT FROM eligibility.subcategory
    CROSS JOIN analysis_scopes AS settings
    WHERE NOT settings.comparable_only OR eligibility.comparable
    GROUP BY GROUPING SETS (
        (settings.exposure_scope, lines.campaign_active),
        (settings.exposure_scope, lines.campaign_active, lines.category)
    )
),
period_metrics AS (
    SELECT
        exposure.exposure_scope,
        exposure.reporting_level,
        exposure.category,
        exposure.campaign_active,
        exposure.eligible_product_group_days,
        COALESCE(activity.sale_baskets, 0) AS sale_baskets,
        COALESCE(activity.sold_units, 0) AS sold_units,
        COALESCE(activity.sales_revenue_usd, 0) AS sales_revenue_usd,
        COALESCE(activity.discounted_sales_revenue_usd, 0) AS discounted_sales_revenue_usd,
        COALESCE(activity.net_revenue_usd, 0) AS net_revenue_usd,
        COALESCE(activity.sold_units, 0) / exposure.eligible_product_group_days
            AS units_per_product_group_day,
        COALESCE(activity.sales_revenue_usd, 0) / exposure.eligible_product_group_days
            AS sales_usd_per_product_group_day
    FROM exposure_counts AS exposure
    LEFT JOIN activity_totals AS activity
      ON exposure.exposure_scope = activity.exposure_scope
     AND exposure.reporting_level = activity.reporting_level
     AND exposure.category IS NOT DISTINCT FROM activity.category
     AND exposure.campaign_active = activity.campaign_active
),
baselines AS (
    SELECT
        *,
        SUM(sales_revenue_usd) OVER period_pair AS combined_sales_usd,
        SUM(discounted_sales_revenue_usd) OVER period_pair AS combined_discounted_sales_usd,
        MAX(units_per_product_group_day) FILTER (WHERE NOT campaign_active) OVER period_pair
            AS noncampaign_units_per_day,
        MAX(sales_usd_per_product_group_day) FILTER (WHERE NOT campaign_active) OVER period_pair
            AS noncampaign_revenue_per_day
    FROM period_metrics
    WINDOW period_pair AS (PARTITION BY exposure_scope, reporting_level, category)
)
SELECT
    exposure_scope,
    reporting_level,
    category,
    CASE WHEN campaign_active THEN 'Campaign period' ELSE 'Outside campaign' END AS campaign_period,
    eligible_product_group_days,
    sale_baskets,
    sold_units,
    sales_revenue_usd,
    discounted_sales_revenue_usd,
    net_revenue_usd,
    ROUND(100.0 * sales_revenue_usd / NULLIF(combined_sales_usd, 0), 4) AS sales_share_pct,
    ROUND(100.0 * combined_discounted_sales_usd / NULLIF(combined_sales_usd, 0), 4)
        AS actual_discounted_sales_share_pct,
    ROUND(units_per_product_group_day, 4) AS units_per_product_group_day,
    ROUND(sales_usd_per_product_group_day, 2) AS sales_usd_per_product_group_day,
    CASE WHEN campaign_active AND exposure_scope = 'Comparable product groups' THEN
        ROUND(100.0 * (units_per_product_group_day / NULLIF(noncampaign_units_per_day, 0) - 1), 4)
    END AS observed_unit_lift_pct,
    CASE WHEN campaign_active AND exposure_scope = 'Comparable product groups' THEN
        ROUND(100.0 * (sales_usd_per_product_group_day / NULLIF(noncampaign_revenue_per_day, 0) - 1), 4)
    END AS observed_sales_lift_pct
FROM baselines
ORDER BY exposure_scope, CASE reporting_level WHEN 'Overall' THEN 0 ELSE 1 END,
    category, campaign_active DESC;

-- Q6. How much do new and repeat customers buy each month?
-- A customer is new in the calendar month of their first observed sale and repeat
-- in every later month in which they buy. Multiple orders in their first month
-- keep them in the New segment. Exclude missing customer IDs from these metrics.
WITH customer_month AS (
    SELECT
        transaction_month,
        customer_id,
        CASE WHEN transaction_month = MIN(customer_first_sale_month)
             THEN 'New' ELSE 'Repeat' END AS customer_segment,
        COUNT(DISTINCT basket_key) AS sale_baskets,
        SUM(line_amount_usd) AS customer_spend_usd
    FROM retail_lines
    WHERE sale_flag AND customer_id IS NOT NULL AND customer_first_sale_month IS NOT NULL
    GROUP BY transaction_month, customer_id
),
segment_month AS (
    SELECT
        transaction_month,
        customer_segment,
        COUNT(*) AS active_customers,
        SUM(sale_baskets) AS sale_baskets,
        SUM(customer_spend_usd) AS sales_revenue_usd,
        AVG(customer_spend_usd) AS avg_customer_spend_usd
    FROM customer_month
    GROUP BY transaction_month, customer_segment
),
segment_spine AS (
    -- Preserve a zero Repeat row when every purchasing customer was new that month.
    SELECT period.transaction_month, segment.customer_segment
    FROM (SELECT DISTINCT transaction_month FROM customer_month) AS period
    CROSS JOIN (VALUES ('New'), ('Repeat')) AS segment(customer_segment)
)
SELECT
    segment_spine.transaction_month,
    segment_spine.customer_segment,
    COALESCE(segment_month.active_customers, 0) AS active_customers,
    ROUND(100.0 * COALESCE(segment_month.active_customers, 0)
        / NULLIF(SUM(segment_month.active_customers) OVER (PARTITION BY segment_spine.transaction_month), 0),
        4) AS customer_share_pct,
    COALESCE(segment_month.sale_baskets, 0) AS sale_baskets,
    COALESCE(segment_month.sales_revenue_usd, 0) AS sales_revenue_usd,
    ROUND(segment_month.avg_customer_spend_usd, 2) AS avg_customer_spend_usd,
    ROUND(segment_month.sales_revenue_usd / NULLIF(segment_month.sale_baskets, 0), 2)
        AS avg_basket_value_usd
FROM segment_spine
LEFT JOIN segment_month USING (transaction_month, customer_segment)
ORDER BY segment_spine.transaction_month, segment_spine.customer_segment;

-- Q7. Which stores rank highest and lowest on net revenue and return rate?
-- A store's return share is its return events divided by all of its sale and
-- return events. Compare transaction counts when interpreting the ranks.
WITH store_totals AS (
    SELECT
        store_id,
        store_name,
        store_country,
        store_city,
        COALESCE(SUM(line_amount_usd) FILTER (WHERE sale_flag), 0) AS gross_sales_usd,
        COALESCE(-SUM(line_amount_usd) FILTER (WHERE return_flag), 0) AS refunds_usd,
        SUM(line_amount_usd) AS net_revenue_usd,
        COUNT(DISTINCT basket_key) FILTER (WHERE sale_flag) AS sale_transactions,
        COUNT(DISTINCT basket_key) FILTER (WHERE return_flag) AS return_transactions,
        COUNT(DISTINCT basket_key) FILTER (WHERE sale_flag OR return_flag) AS total_transactions
    FROM retail_lines
    GROUP BY store_id, store_name, store_country, store_city
),
store_rates AS (
    SELECT *, 100.0 * return_transactions / NULLIF(total_transactions, 0) AS return_rate_pct
    FROM store_totals
)
SELECT
    store_id,
    store_name,
    store_country,
    store_city,
    gross_sales_usd,
    refunds_usd,
    net_revenue_usd,
    sale_transactions,
    return_transactions,
    total_transactions,
    ROUND(return_rate_pct, 4) AS return_rate_pct,
    DENSE_RANK() OVER (ORDER BY net_revenue_usd DESC) AS highest_revenue_rank,
    DENSE_RANK() OVER (ORDER BY net_revenue_usd ASC) AS lowest_revenue_rank,
    DENSE_RANK() OVER (ORDER BY return_rate_pct DESC NULLS LAST) AS highest_return_rate_rank,
    DENSE_RANK() OVER (ORDER BY return_rate_pct ASC NULLS LAST) AS lowest_return_rate_rank
FROM store_rates
ORDER BY highest_revenue_rank, store_id;

-- Q8. Which product price bands contribute most to net revenue and returns?
-- Use the pre-discount unit price in constant USD. Return unit share is the
-- share of all returned units contributed by a band. The separate return unit
-- rate uses the band's sold + returned units as the denominator.
WITH band_totals AS (
    SELECT
        price_band,
        MIN(CASE
            WHEN unit_price_usd IS NULL THEN 6
            WHEN unit_price_usd < 25 THEN 1
            WHEN unit_price_usd < 50 THEN 2
            WHEN unit_price_usd < 75 THEN 3
            WHEN unit_price_usd < 100 THEN 4
            ELSE 5 END) AS band_order,
        COALESCE(SUM(units) FILTER (WHERE sale_flag), 0) AS sold_units,
        COALESCE(SUM(units) FILTER (WHERE return_flag), 0) AS returned_units,
        COALESCE(SUM(line_amount_usd) FILTER (WHERE sale_flag), 0) AS gross_sales_usd,
        COALESCE(-SUM(line_amount_usd) FILTER (WHERE return_flag), 0) AS refunds_usd,
        SUM(line_amount_usd) AS net_revenue_usd
    FROM retail_lines
    GROUP BY price_band
)
SELECT
    price_band,
    sold_units,
    returned_units,
    gross_sales_usd,
    refunds_usd,
    net_revenue_usd,
    ROUND(100.0 * net_revenue_usd / NULLIF(SUM(net_revenue_usd) OVER (), 0), 4)
        AS net_revenue_share_pct,
    ROUND(100.0 * refunds_usd / NULLIF(SUM(refunds_usd) OVER (), 0), 4) AS refund_value_share_pct,
    ROUND(100.0 * returned_units / NULLIF(SUM(returned_units) OVER (), 0), 4) AS return_unit_share_pct,
    ROUND(100.0 * returned_units / NULLIF(sold_units + returned_units, 0), 4) AS return_unit_rate_pct
FROM band_totals
ORDER BY band_order, price_band;

-- Q9. How many items and how much revenue does a sale basket generate by country?
-- Country represents the shop that recorded the invoice. Count quantities, not
-- product rows, for basket size. Exclude return documents from shopping baskets.
WITH baskets AS (
    SELECT
        store_country,
        basket_key,
        SUM(units) AS basket_units,
        SUM(line_amount_usd) AS basket_revenue_usd
    FROM retail_lines
    WHERE sale_flag
    GROUP BY store_country, basket_key
)
SELECT
    store_country,
    COUNT(*) AS sale_baskets,
    SUM(basket_units) AS items_sold,
    SUM(basket_revenue_usd) AS sales_revenue_usd,
    ROUND(AVG(basket_units), 3) AS avg_items_per_basket,
    ROUND(AVG(basket_revenue_usd), 2) AS avg_revenue_per_basket_usd
FROM baskets
GROUP BY store_country
ORDER BY avg_revenue_per_basket_usd DESC, store_country;

-- Q10. How does month-over-month net revenue change for the business and its
-- three largest categories? Rank categories once over the full dataset.
-- The date spine preserves empty months. Comparisons involving a partial edge
-- month are flagged so a shorter reporting window is visible.
WITH coverage AS (
    SELECT MIN(transaction_date) AS first_date, MAX(transaction_date) AS last_date
    FROM retail_lines
),
months AS (
    SELECT
        month_start::DATE AS transaction_month,
        first_date > month_start OR last_date < LAST_DAY(month_start) AS partial_month
    FROM coverage
    CROSS JOIN LATERAL GENERATE_SERIES(
        DATE_TRUNC('month', first_date),
        DATE_TRUNC('month', last_date),
        INTERVAL 1 MONTH
    ) AS series(month_start)
),
category_ranks AS (
    SELECT
        category,
        ROW_NUMBER() OVER (ORDER BY SUM(line_amount_usd) DESC, category) AS category_rank
    FROM retail_lines
    GROUP BY category
),
series_catalog AS (
    SELECT
        'Overall' AS series_level,
        'All categories' AS reporting_group,
        0 AS series_order
    UNION ALL
    SELECT 'Category', category, category_rank
    FROM category_ranks
    WHERE category_rank <= 3
),
revenue AS (
    SELECT
        transaction_month,
        CASE WHEN GROUPING(category) = 1 THEN 'Overall' ELSE 'Category' END AS series_level,
        CASE WHEN GROUPING(category) = 1 THEN 'All categories' ELSE category END AS reporting_group,
        SUM(line_amount_usd) AS net_revenue_usd
    FROM retail_lines
    GROUP BY GROUPING SETS ((transaction_month), (transaction_month, category))
),
filled_months AS (
    SELECT
        months.transaction_month,
        series_catalog.series_level,
        series_catalog.reporting_group,
        series_catalog.series_order,
        months.partial_month,
        COALESCE(revenue.net_revenue_usd, 0) AS net_revenue_usd
    FROM months
    CROSS JOIN series_catalog
    LEFT JOIN revenue USING (transaction_month, series_level, reporting_group)
),
comparisons AS (
    SELECT
        *,
        LAG(net_revenue_usd) OVER timeline AS prior_month_net_revenue_usd,
        LAG(partial_month) OVER timeline AS prior_month_partial
    FROM filled_months
    WINDOW timeline AS (PARTITION BY series_level, reporting_group ORDER BY transaction_month)
)
SELECT
    transaction_month,
    series_level,
    reporting_group,
    NULLIF(series_order, 0) AS category_rank,
    partial_month,
    net_revenue_usd,
    prior_month_net_revenue_usd,
    ROUND(100.0 * (net_revenue_usd - prior_month_net_revenue_usd)
        / NULLIF(prior_month_net_revenue_usd, 0), 4) AS mom_growth_pct,
    CASE WHEN prior_month_partial IS NOT NULL THEN partial_month OR prior_month_partial END
        AS comparison_has_partial_month
FROM comparisons
ORDER BY transaction_month, series_order;
