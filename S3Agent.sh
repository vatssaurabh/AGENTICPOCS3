#!/bin/bash
set -e

# -------------------------------
# Create project folder if missing
# -------------------------------
mkdir -p s3-agent
cd s3-agent

# -------------------------------
# Terraform files
# -------------------------------
cat > main.tf <<'EOF'
provider "aws" {
  region = "us-east-1"
}
EOF

cat > iam.tf <<'EOF'
resource "aws_iam_role" "lambda_role" {
  name = "s3-agent-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Principal = { Service = "lambda.amazonaws.com" },
      Action = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_policy" "lambda_policy" {
  name = "s3-agent-policy"

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Effect   = "Allow",
        Action   = ["s3:ListBucket", "s3:GetObject", "s3:HeadObject"],
        Resource = [
          "arn:aws:s3:::*",
          "arn:aws:s3:::*/*"
        ]
      },
      {
        Effect   = "Allow",
        Action   = ["bedrock:InvokeModel"],
        Resource = "*"
      },
      {
        Effect   = "Allow",
        Action   = ["ses:SendEmail", "ses:SendRawEmail"],
        Resource = "*"
      },
      {
        Effect   = "Allow",
        Action   = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ],
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_attach" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = aws_iam_policy.lambda_policy.arn
}
EOF

cat > lambda.tf <<'EOF'
resource "aws_lambda_function" "s3_agent" {
  function_name = "s3-agent"
  runtime       = "python3.9"
  role          = aws_iam_role.lambda_role.arn
  handler       = "s3_agent.lambda_handler"

  filename         = "${path.module}/lambda.zip"
  source_code_hash = filebase64sha256("${path.module}/lambda.zip")

  timeout      = 60
  memory_size  = 512

  environment {
    variables = {
      EMAIL_FROM = "vatsdiaries@gmail.com"
      EMAIL_TO   = "vats.saurabh2010@gmail.com"
      SES_REGION = "us-east-1"
      AGENT_MODE = "experimental"
    }
  }
}

resource "aws_lambda_permission" "allow_api" {
  statement_id  = "AllowExecutionFromAPIGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.s3_agent.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"
}
EOF

cat > apigateway.tf <<'EOF'
resource "aws_apigatewayv2_api" "http_api" {
  name          = "s3-agent-api"
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_integration" "lambda_integration" {
  api_id             = aws_apigatewayv2_api.http_api.id
  integration_type   = "AWS_PROXY"
  integration_uri    = aws_lambda_function.s3_agent.invoke_arn
  integration_method = "POST"
}

resource "aws_apigatewayv2_route" "default_route" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "POST /agent"
  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
}

resource "aws_apigatewayv2_stage" "default_stage" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "$default"
  auto_deploy = true
}

output "api_endpoint" {
  value = aws_apigatewayv2_api.http_api.api_endpoint
}
EOF

cat > outputs.tf <<'EOF'
output "lambda_function_name" {
  value = aws_lambda_function.s3_agent.function_name
}

output "api_url" {
  value = "${aws_apigatewayv2_api.http_api.api_endpoint}/agent"
}
EOF

# -------------------------------
# Python Lambda code
# -------------------------------
cat > s3_agent.py <<'EOF'
import boto3
import json
import re
import os
from RestrictedPython import compile_restricted, safe_globals

# AWS Clients
s3 = boto3.client("s3")
ses = boto3.client("ses", region_name=os.environ.get("SES_REGION", "us-east-1"))
bedrock = boto3.client("bedrock-runtime", region_name="us-east-1")

EMAIL_FROM = os.environ.get("EMAIL_FROM")
EMAIL_TO   = os.environ.get("EMAIL_TO")
AGENT_MODE = os.environ.get("AGENT_MODE", "safe")

# ------------------------------
# JSON Serializer
# ------------------------------
def default_serializer(obj):
    if hasattr(obj, "isoformat"):
        return obj.isoformat()
    raise TypeError(f"Object of type {type(obj)} is not JSON serializable")

# --------------------------
# SAFE MODE (JSON Dispatcher)
# --------------------------
def call_bedrock_json(prompt):
    response = bedrock.invoke_model(
        modelId="meta.llama3-8b-instruct-v1:0",
        body=json.dumps({
            "prompt": f"""
            Convert the following request into JSON ONLY.
            No explanations. No code. Just valid JSON.

            Request: {prompt}

            Example:
            {{
              "action": "list",
              "bucket": "saurabhaiaws",
              "prefix": null,
              "key": null
            }}
            """,
            "max_gen_len": 200,
            "temperature": 0.0,
            "top_p": 1.0
        })
    )
    result = json.loads(response["body"].read())
    raw_output = result["generation"].strip()
    match = re.search(r"\{(?:[^{}]|(?:\{[^{}]*\}))*\}", raw_output, re.DOTALL)
    if not match:
        raise ValueError(f"Invalid JSON from model: {raw_output}")
    return json.loads(match.group(0))

def list_files(bucket, prefix=None):
    kwargs = {"Bucket": bucket}
    if prefix:
        kwargs["Prefix"] = prefix
    resp = s3.list_objects_v2(**kwargs)
    return [
        {"Key": obj["Key"], "Size": obj["Size"], "LastModified": obj["LastModified"].isoformat()}
        for obj in resp.get("Contents", [])
    ]

def get_file_size(bucket, key):
    resp = s3.head_object(Bucket=bucket, Key=key)
    return {"Key": key, "Size": resp["ContentLength"]}

def execute_dispatch(intent):
    action = intent.get("action")
    bucket = intent.get("bucket")
    prefix = intent.get("prefix")
    key    = intent.get("key")

    if action == "list":
        return list_files(bucket, prefix)
    elif action == "size":
        if key:
            return get_file_size(bucket, key)
        else:
            files = list_files(bucket, prefix)
            return {"bucket": bucket, "prefix": prefix, "total_size": sum(f["Size"] for f in files)}
    return {"error": f"Invalid action: {action}"}

# ------------------------------
# EXPERIMENTAL MODE (Sandboxed)
# ------------------------------
ALLOWED_APIS = ["list_objects_v2", "head_object", "list_buckets"]

def sanitize_code(code: str) -> str:
    code = re.sub(r"```.*?```", "", code, flags=re.DOTALL)
    code = re.sub(r"(?i)output\s*[:\-]*", "", code)
    code = re.sub(r'"""[.\s\S]*?"""', "", code)
    code = re.sub(r"'''[.\s\S]*?'''", "", code)
    code = "\n".join(line for line in code.splitlines() if not line.strip().startswith("#"))
    return code.strip()

def validate_code(code):
    for line in code.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if "s3." in stripped and not any(api in stripped for api in ALLOWED_APIS):
            raise ValueError(f"Unauthorized API: {line.strip()}")

def call_bedrock_code(prompt):
    response = bedrock.invoke_model(
        modelId="meta.llama3-8b-instruct-v1:0",
        body=json.dumps({
            "prompt": f"""
You are an API code generator. 
Return ONLY valid Python boto3 code.

Request: {prompt}

Rules:
- ❌ Do not include markdown, explanations, comments, or labels.
- ✅ Use only boto3 client s3.
- ✅ Always use s3.list_objects_v2 (never s3.list_objects).
- ✅ Final result must be assigned to variable result.
- Must be one valid Python statement.

Example:
result = s3.list_objects_v2(Bucket="saurabhaiaws")["Contents"]
""",
            "max_gen_len": 100,
            "temperature": 0.0,
            "top_p": 1.0
        })
    )
    result = json.loads(response["body"].read())
    raw = result["generation"].strip()
    return sanitize_code(raw)

def run_sandboxed(code):
    safe_code = sanitize_code(code)
    validate_code(safe_code)
    byte_code = compile_restricted(safe_code, "<string>", "exec")
    sandbox_globals = dict(safe_globals)
    sandbox_globals["s3"] = s3
    sandbox_globals["_print_"] = lambda x: None
    local_vars = {}
    exec(byte_code, sandbox_globals, local_vars)
    return local_vars.get("result", None)

# ------------------------------
# EMAIL SENDER
# ------------------------------
def send_email(prompt, response):
    if not EMAIL_FROM or not EMAIL_TO:
        return
    ses.send_email(
        Source=EMAIL_FROM,
        Destination={"ToAddresses": [EMAIL_TO]},
        Message={
            "Subject": {"Data": f"S3 Agent Response for: {prompt}"},
            "Body": {"Text": {"Data": json.dumps(response, indent=2, default=default_serializer)}}
        }
    )

# ------------------------------
# MAIN HANDLER
# ------------------------------
def ai_agent(prompt):
    if AGENT_MODE == "safe":
        intent = call_bedrock_json(prompt)
        response = execute_dispatch(intent)
    else:
        code = call_bedrock_code(prompt)
        response = run_sandboxed(code)

    send_email(prompt, response)
    return response

def lambda_handler(event, context):
    body = json.loads(event.get("body", "{}")) if "body" in event else event
    prompt = body.get("prompt", "List files in bucket my-demo-bucket")
    try:
        result = ai_agent(prompt)
        return {"statusCode": 200, "body": json.dumps(result, default=default_serializer)}
    except Exception as e:
        return {"statusCode": 500, "body": json.dumps({"error": str(e)})}
EOF

# -------------------------------
# Package Lambda with dependencies
# -------------------------------
pip install --target ./package RestrictedPython

cp s3_agent.py package/

cd package
zip -r ../lambda.zip .
cd ..

cd ..
zip -r s3-agent.zip s3-agent
