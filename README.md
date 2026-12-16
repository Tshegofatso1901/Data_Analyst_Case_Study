# 📊 BrightLearn Data Analyst Assessment | Retail Pharmacy Analysis

## 📌 Project Overview

This project focuses on analysing the performance of a retail pharmacy group operating across 40 stores in South Africa.

The business sells products across four main categories:

- Front Shop
- Dispensary
- Beauty
- Baby

The objective is to analyse sales performance, customer spending, product performance, marketing campaigns and business operations to generate meaningful insights and support data-driven decision-making.

The project covers the assessment period and uses Python for data analysis and visualisation.

## 🎯 Project Objectives

The main objectives of this project are to:

- Analyse net sales across product categories and fiscal periods.
- Understand Wellness Club membership and annual customer spending.
- Identify the main drivers of sales growth across stores and categories.
- Compare sales performance between price and volume changes.
- Evaluate the accuracy of Marketing's sales reports.
- Measure the effectiveness of the March 2026 Wellness Club campaign.
- Analyse existing business reports and identify inconsistencies.
- Develop practical business recommendations based on the findings.

## 📂 Dataset Description

The assessment provides ten tables representing a simulated retail pharmacy business.

| Dataset | Description |
|---|---|
| fact_sales_line | Individual product lines within sales transactions |
| fact_campaign_audience | Members selected for marketing campaigns |
| dim_customer | Customer information and membership tier history |
| dim_product | Product details and prescription indicators |
| dim_store | Store information |
| dim_date | Calendar and 4-4-5 fiscal calendar information |
| legacy_reports | Existing business reports and their definitions |
| legacy_report_figures | Previously published report figures |
| product_cost_greg | Product cost information |
| mkt_category_month | Marketing's monthly category sales summary |

## 🛠️ Tools and Technologies

- **Python:** Data analysis and manipulation.
- **Pandas:** Data cleaning and data manipulation.
- **NumPy:** Numerical calculations.
- **Matplotlib:** Data visualisation.
- **Seaborn:** Statistical data visualisation.
- **DuckDB:** Database management and querying.
- **Jupyter Notebook:** Interactive data analysis.
- **GitHub:** Project documentation and version control.

## 🔍 Project Methodology

### 1. Data Understanding
- Explore the available datasets.
- Understand the structure of each table.
- Identify relationships between datasets.

### 2. Data Cleaning and Preparation
- Check for missing values.
- Identify duplicate records.
- Validate data types.
- Check relationships between tables.
- Prepare datasets for analysis.

### 3. Data Analysis

The analysis focuses on six main business questions:

**Question 1: Net Sales Performance**

Analyse net sales by product category across FY2026 fiscal periods and FY2027 periods to date.

**Question 2: Wellness Club Membership**

Determine the number of Wellness Club members and calculate annual member spending.

**Question 3: Sales Growth Analysis**

Investigate sales growth across categories and stores over the 18-month period, identifying whether growth comes from price or sales volume.

**Question 4: Category Profitability**

Compare Marketing's sales summary with the gold-layer data, investigate differences and assess which figures
