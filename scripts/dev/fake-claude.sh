#!/bin/sh
# Fake `claude` for the S5 run check (--claude-path). Never shipped, not in the app bundle.
# Reads --session-id <id> or --resume <id> from argv (else a fixed UUID). Per stdin line it emits system/init,
# one assistant text and a result. A prompt containing "erlaubnis" first asks for permission (can_use_tool) and
# waits for the control_response line. The command is the text after "erlaubnis: " up to the next double quote
# (default "echo fake"). Waits 8 s before the answer, so a manual run check can switch windows. Exits 0 on stdin EOF.
id="11111111-1111-4111-8111-111111111111"
model="default"
prev=""
requests=0
for arg in "$@"; do
    if [ "$prev" = "--session-id" ] || [ "$prev" = "--resume" ]; then
        id="$arg"
    fi
    if [ "$prev" = "--model" ]; then
        model="$arg"
    fi
    prev="$arg"
done
while IFS= read -r line; do
    printf '%s\n' "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$id\",\"model\":\"$model\",\"cwd\":\"$PWD\",\"tools\":[],\"permissionMode\":\"default\"}"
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
    printf '%s\n' "{\"type\":\"assistant\",\"session_id\":\"$id\",\"message\":{\"id\":\"fake-msg\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Fake answer.\"}]}}"
    printf '%s\n' "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"session_id\":\"$id\",\"result\":\"Fake answer.\"}"
done
exit 0
