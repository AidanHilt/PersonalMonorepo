# The message inbox extension, driven through node --test.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # The message inbox extension (personas/work/agent/extensions/message-inbox).
  # Its logic is plain .mjs, so `node --test` drives it without a
  # TypeScript toolchain; index.ts is then asserted to be wired to the
  # payload the tests ran.
  message-inbox =
    pkgs.runCommand "message-inbox-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        inbox = ../../personas/work/agent/extensions/message-inbox/inbox.mjs;
        inboxTest = ../../tests/message-inbox.test.mjs;
        index = ../../personas/work/agent/extensions/message-inbox/index.ts;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "message-inbox-check FAIL: $*" >&2
          exit 1
        }

        cp "$inbox" "$work/inbox.mjs"
        cp "$inboxTest" "$work/message-inbox.test.mjs"

        log="$work/test.log"
        if ! (cd "$work" && node --test message-inbox.test.mjs) >"$log" 2>&1; then
          # Counters first, then one line per failure.
          grep -E '^[[:space:]]*(ℹ|# )' "$log" | head -8 || true
          awk '
            /^(✖|not ok)/ && !/failing tests/ { name = $0 }
            /AssertionError|Error:|ERR_/ { if (name != "") { print name " :: " $0; name = "" } }
          ' "$log" | head -20 || true
          fail "the message-inbox tests failed"
        fi

        # The shipped extension imports the payload the tests ran.
        grep -Fq 'from "./inbox.mjs"' "$index" ||
          fail "index.ts no longer imports ./inbox.mjs"
        grep -Fq 'directory: INBOX_DIRECTORY' "$index" ||
          fail "index.ts no longer watches the fixed inbox directory"
        grep -Fq 'pi.sendMessage(message, DELIVERY)' "$index" ||
          fail "index.ts no longer delivers inbox messages with DELIVERY"
        grep -Fq 'pi.on("session_start"' "$index" ||
          fail "index.ts no longer initializes the inbox on session_start"
        grep -Fq 'inbox?.stop();' "$index" ||
          fail "index.ts no longer closes the watcher on session_shutdown"

        # Inbox messages are custom messages: never user input.
        if grep -Fq 'sendUserMessage' "$index"; then
          fail "index.ts delivers inbox messages as user input"
        fi

        touch $out
      '';
}
