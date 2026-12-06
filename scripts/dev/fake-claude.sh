#!/bin/sh
# Fake `claude` for the S5 run check (--claude-path). Never shipped, not in the app bundle.
# Reads --session-id <id> or --resume <id> from argv (else a fixed UUID). Per stdin line it emits system/init,
# one assistant text and a result. A prompt containing "erlaubnis" first asks for permission (can_use_tool) and
# waits for the control_response line. The command is the text after "erlaubnis: " up to the next double quote
# (default "echo fake"). Waits 8 s before the answer, so a manual run check can switch windows. Exits 0 on stdin EOF.
# S8: `--append-system-prompt-file <path>` is read and its first line is quoted in the answer. A `set_model` control
# request is answered at once with the model it names (no turn), and every turn ends with a `rate_limit_event`.
id="11111111-1111-4111-8111-111111111111"
model="default"
prev=""
requests=0
promptfile=""
for arg in "$@"; do
    if [ "$prev" = "--session-id" ] || [ "$prev" = "--resume" ]; then
        id="$arg"
    fi
    if [ "$prev" = "--model" ]; then
        model="$arg"
    fi
    if [ "$prev" = "--append-system-prompt-file" ]; then
        promptfile="$arg"
    fi
    prev="$arg"
done
while IFS= read -r line; do
    case "$line" in
        *'"set_model"'*)
            alias=$(printf '%s' "$line" | sed -n 's/.*"model":"\([^"]*\)".*/\1/p')
            model="$alias"
            request_id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
            printf '%s\n' "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"$request_id\",\"response\":{\"model\":\"claude-$alias-5-5\"}}}"
            continue
            ;;
    esac
    printf '%s\n' "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$id\",\"model\":\"$model\",\"cwd\":\"$PWD\",\"tools\":[],\"permissionMode\":\"default\"}"
    prompt_head=""
    if [ -n "$promptfile" ] && [ -r "$promptfile" ]; then
        prompt_head=$(head -n 1 "$promptfile" | tr -d '"\\')
    fi
    case "$line" in
        *erlaubnis*)
            cmd=$(printf '%s' "$line" | sed -n 's/.*erlaubnis: *\([^"]*\)".*/\1/p')
            [ -n "$cmd" ] || cmd="echo fake"
            requests=$((requests + 1))
            printf '%s\n' "{\"type\":\"control_request\",\"request_id\":\"fake-req-$requests\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"tool_use_id\":\"fake-tool-$requests\",\"input\":{\"command\":\"$cmd\"}}}"
            IFS= read -r answer
            ;;
    esac
    # Pause so that a manual run check can switch windows before the turn ends.
    sleep 8
    printf '%s\n' "{\"type\":\"assistant\",\"session_id\":\"$id\",\"message\":{\"id\":\"fake-msg\",\"model\":\"$model\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Fake answer. $prompt_head\"}]}}"
    printf '%s\n' "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"allowed\",\"resetsAt\":1796561400,\"rateLimitType\":\"five_hour\",\"isUsingOverage\":false,\"unifiedWindows\":{\"five_hour\":{\"utilization\":0.42,\"resetsAt\":1796561400,\"status\":\"allowed\"},\"seven_day\":{\"utilization\":0.13,\"resetsAt\":1797098400,\"status\":\"allowed\"}}},\"session_id\":\"$id\"}"
    printf '%s\n' "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"session_id\":\"$id\",\"result\":\"Fake answer.\"}"
done
exit 0
