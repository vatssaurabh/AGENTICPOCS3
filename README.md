basic s3 poc for learning agentic ai
aws logs tail /aws/lambda/s3-agent --follow
curl -X POST -H "Content-Type: application/json" -d '{"prompt":"List all files in bucket saurabhaiaws"}' https://ryqev61z8c.execute-api.us-east-1.amazonaws.com/agent
aws lambda update-function-configuration --function-name s3-agent --environment "Variables={AGENT_MODE=safe,EMAIL_FROM=vatsdiaries@gmail.com,EMAIL_TO=vats.saurabh2010@gmail.com,SES_REGION=us-east-1}"
