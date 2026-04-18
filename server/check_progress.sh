#!/bin/bash

# Usage: ./check_progress.sh <job_id>

if [ -z "$1" ]; then
    echo "Usage: $0 <job_id>"
    echo "Example: $0 d07e3c12-1917-4b92-8508-dbde9b9a07d9"
    exit 1
fi

JOB_ID=$1

echo "Checking progress for job: $JOB_ID"
echo "Press Ctrl+C to stop"
echo ""

while true; do
    # Clear screen
    clear

    # Show current time
    echo "🕐 $(date '+%H:%M:%S')"
    echo ""

    # Get status
    RESPONSE=$(curl -s http://localhost:8000/api/status/$JOB_ID)

    # Parse and display
    STATUS=$(echo $RESPONSE | python3 -c "import sys, json; print(json.load(sys.stdin).get('status', 'unknown'))" 2>/dev/null)
    PROGRESS=$(echo $RESPONSE | python3 -c "import sys, json; p = json.load(sys.stdin).get('progress'); print(f'{p:.1%}' if p else 'N/A')" 2>/dev/null)

    echo "📊 Status: $STATUS"
    echo "⏳ Progress: $PROGRESS"
    echo ""

    # Show full response
    echo "Full response:"
    echo $RESPONSE | python3 -m json.tool 2>/dev/null || echo $RESPONSE

    # Check if completed or failed
    if [ "$STATUS" = "completed" ]; then
        echo ""
        echo "✅ Job completed!"
        echo "Download with:"
        echo "curl -O http://localhost:8000/api/download/$JOB_ID"
        break
    elif [ "$STATUS" = "failed" ]; then
        echo ""
        echo "❌ Job failed!"
        break
    fi

    # Wait 2 seconds
    sleep 2
done
