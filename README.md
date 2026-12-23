# Global Fashion Retail Analytics

Retail analytics capstone using 6,416,827 transaction lines across 35 stores and seven markets. The data runs from January 2023 through March 18, 2025.

## Deliverables

| Deliverable | Open |
| --- | --- |
| All 10 annotated SQL queries | [Retail Analysis SQL](Retail_Analysis.sql) |
| Full source, SQL outputs, guide and dashboard images | [Source and results archive](Global_Fashion_Retail_Source_and_Results.zip) |
| Interactive five-page dashboard | [Download the packaged Tableau workbook](https://github.com/akshayagsps/global-fashion-retail-analytics/releases/download/v1.0.0/Global_Fashion_Retail.twbx) |
| Editable 14-slide presentation | [PowerPoint](Global_Fashion_Retail_Capstone.pptx) |
| Strategic recommendations | [Insights report](Global_Fashion_Retail_Insights.docx) |

The Tableau workbook contains its analytical extract. Open it locally in Tableau Desktop or Tableau Desktop Public Edition. It covers sales and returns, geography, categories and products, promotions, and customer behaviour. The shared controls are date range, country, category, payment method and store ID.

## Main findings

- Net revenue was **$282.23 million** in fixed 2024 USD equivalents. There were **213,779 return events** out of **4,551,049 posted events**, or **4.70%**.
- The **Feminine** category produced **49.55%** of net revenue.
- Actual discounted lines made up **18.88%** of gross sales. Average sales per comparable product-group day were **179.28% higher** in campaign periods. This is a descriptive comparison that can reflect seasonality and product mix.
- The optional 90-day repeat-purchase model scored **0.570 ROC AUC** on a chronological holdout. Its targeting benefit over recency alone was small.

The source archive includes all ten CSV results, definitions, a bulk loader, query runner, an optional modeling script, and the Tableau builder. The raw course archive and its direct identifiers stay local. The Tableau extract uses generated numeric customer and basket keys. March 2025 is a partial month.

[Course SQL import example](https://github.com/Ayushi0214/SQL-Python-Ecommerce-Project/blob/main/csv_to_sql.py) · [Federal Reserve exchange rates](https://www.federalreserve.gov/releases/g5a/20260105/)
