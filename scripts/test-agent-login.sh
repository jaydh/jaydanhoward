#!/usr/bin/env bash
# Tests agent_login / agent_comments_jq (lib.sh) for user, [bot] and app/ forms.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
fail=0
ok() { [ "$1" = "$2" ] || { echo "FAIL: $3: got '$1' want '$2'"; fail=1; }; }

for good in circle-agent 'circle-agent[bot]' app/circle-agent; do
  AGENT_LOGIN=$good; ok "$(agent_login)" "$good" "accepts $good"
done
for bad in '' 'a b' 'app/' 'x/y' 'app/app/x' '-x' 'a"b'; do
  AGENT_LOGIN=$bad; gh() { return 1; }
  agent_login >/dev/null 2>&1; ok "$?" 1 "rejects '$bad'"
done
unset -f gh

sel() { # login author -> count of matching comments
  AGENT_LOGIN=$1
  printf '{"comments":[{"author":{"login":"%s"}}]}' "$2" |
    jq "[$(agent_comments_jq) 1] | length"
}
ok "$(sel circle-agent circle-agent)" 1 "user matches self"
ok "$(sel circle-agent 'circle-agent[bot]')" 0 "user ignores bot"
ok "$(sel 'circle-agent[bot]' app/circle-agent)" 1 "bot matches app/"
ok "$(sel app/circle-agent 'circle-agent[bot]')" 1 "app/ matches bot"
ok "$(sel 'circle-agent[bot]' circle-agent)" 0 "bot ignores bare human"
ok "$(sel app/circle-agent circle-agent)" 0 "app ignores bare human"
# ops.sh counts "**Review (" comments per PR, only from the agent.
OPS_FILTER='select(.body|startswith("**Review ("))'
grep -qF "$OPS_FILTER" "$ROOT/scripts/ops.sh" || { echo "FAIL: ops.sh review filter changed; update this test"; fail=1; }
review_count() { # login -> count over a mixed PR comment list
  AGENT_LOGIN=$1
  cat <<'J' | jq "[$(agent_comments_jq)$OPS_FILTER] | length"
{"comments":[
 {"author":{"login":"circle-agent"},"body":"**Review (abc)** ok"},
 {"author":{"login":"circle-agent"},"body":"**Review (def)** changes"},
 {"author":{"login":"circle-agent"},"body":"unrelated agent comment"},
 {"author":{"login":"someone-else"},"body":"**Review (fake)** spoofed"},
 {"author":{"login":"circle-agent[bot]"},"body":"**Review (bot)** other form"}
]}
J
}
ok "$(review_count circle-agent)" 2 "review count excludes non-agent comments"
[ $fail = 0 ] && echo "ok"
exit $fail
