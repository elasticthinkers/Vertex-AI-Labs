#!/bin/bash
# ====================================================
# GSP1289: Create a RAG Application with BigQuery
# Full Automated Script
# ====================================================

# Set Environment Variables
export PROJECT_ID=$(gcloud config get-value project)
export REGION=us
echo "Project ID: $PROJECT_ID"

# Enable Vertex AI API
echo "Enabling Vertex AI API..."
gcloud services enable aiplatform.googleapis.com

# Create BigQuery Connection
echo "Creating BigQuery Connection..."
bq mk --connection --location=$REGION --project_id=$PROJECT_ID \
    --connection_type=CLOUD_RESOURCE embedding_conn || true

# Grant IAM Permissions
echo "Retrieving Service Account and Granting Permissions..."
SERVICE_ACCOUNT=$(bq show --format=json --connection $REGION.embedding_conn | jq -r '.cloudResource.serviceAccountId')

gcloud projects add-iam-policy-binding $PROJECT_ID \
    --member="serviceAccount:$SERVICE_ACCOUNT" \
    --role="roles/bigquery.dataOwner" > /dev/null

gcloud projects add-iam-policy-binding $PROJECT_ID \
    --member="serviceAccount:$SERVICE_ACCOUNT" \
    --role="roles/aiplatform.user" > /dev/null

# PAUSE: Waiting for IAM permissions to propagate
echo "Waiting 30 seconds for IAM permissions to propagate..."
sleep 30

# Create Dataset & Embedding Model
echo "Setting up Dataset and Embedding Model..."
bq mk --dataset --force --location=$REGION $PROJECT_ID:CustomerReview

bq query --use_legacy_sql=false \
"CREATE OR REPLACE MODEL \`CustomerReview.Embeddings\`
REMOTE WITH CONNECTION \`$REGION.embedding_conn\`
OPTIONS (ENDPOINT = 'gemini-embedding-001');"

# Load CSV Data
echo "Loading Customer Reviews Data..."
bq query --use_legacy_sql=false \
"LOAD DATA OVERWRITE CustomerReview.customer_reviews
(
    customer_review_id INT64,
    customer_id INT64,
    location_id INT64,
    review_datetime DATETIME,
    review_text STRING,
    social_media_source STRING,
    social_media_handle STRING
)
FROM FILES (
    format = 'CSV',
    uris = ['gs://spls/gsp1249/customer_reviews.csv']
);"

# Generate Embeddings
echo "Generating Embeddings..."
bq query --use_legacy_sql=false \
"CREATE OR REPLACE TABLE \`CustomerReview.customer_reviews_embedded\` AS
SELECT * FROM ML.GENERATE_EMBEDDING(
    MODEL \`CustomerReview.Embeddings\`,
    (SELECT review_text AS content FROM \`CustomerReview.customer_reviews\`)
);"

# Vector Search (Exact Match Mode)
echo "Performing Vector Search..."
bq query --use_legacy_sql=false \
"CREATE OR REPLACE TABLE \`CustomerReview.vector_search_result\` AS
SELECT
    query.query,
    base.content
FROM
    VECTOR_SEARCH(
        TABLE \`CustomerReview.customer_reviews_embedded\`,
        'ml_generate_embedding_result',
        (
            SELECT
                ml_generate_embedding_result,
                content AS query
            FROM
                ML.GENERATE_EMBEDDING(
                    MODEL \`CustomerReview.Embeddings\`,
                    (SELECT 'service' AS content)
                )
        ),
        top_k => 5
    );"

# RAG Generation with Gemini
echo "Generating RAG Response..."
bq query --use_legacy_sql=false \
"CREATE OR REPLACE MODEL \`CustomerReview.Gemini\`
REMOTE WITH CONNECTION \`$REGION.embedding_conn\`
OPTIONS (ENDPOINT = 'gemini-2.5-flash');"

bq query --use_legacy_sql=false \
"SELECT
    ml_generate_text_llm_result AS generated_answer
FROM
    ML.GENERATE_TEXT(
        MODEL \`CustomerReview.Gemini\`,
        (
            SELECT
                CONCAT(
                    'Summarize what customers think about our services based on these reviews: ',
                    COALESCE(STRING_AGG(FORMAT('Review: %s', base.content), '\\n'), 'No reviews found.')
                ) AS prompt
            FROM
                \`CustomerReview.vector_search_result\` AS base
        ),
        STRUCT(
            0.4 AS temperature,
            300 AS max_output_tokens,
            TRUE AS flatten_json_output
        )
    );"

echo "Script Completed Successfully."
