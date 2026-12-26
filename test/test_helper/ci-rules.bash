# test/test_helper/ci-rules.bash — simulate GitLab's first-match-wins `rules:`
# for one job of the engine's pipeline.
#
# ci_eval_job <job> [VAR=value ...] prints "included" or "excluded". A variable
# the caller does not pass is unset, which GitLab compares as an empty string.

ci_eval_job() {
  python3 - "$@" << 'PY'
import re
import sys

import yaml

job = sys.argv[1]
variables = dict(kv.split("=", 1) for kv in sys.argv[2:])
rules = yaml.safe_load(open(".gitlab-ci.yml"))[job].get("rules", [])


def literal(token):
    token = token.strip()
    if token[:1] in ('"', "'"):
        return token[1:-1]
    return token


def clause(text):
    text = text.strip()
    if text == "always":
        return True
    match = re.fullmatch(r"\$(\w+)\s*(==|!=|=~)\s*(.+)", text)
    if match:
        left = variables.get(match.group(1), "")
        op, rhs = match.group(2), match.group(3).strip()
        if op == "=~":
            body = rhs[1:rhs.rfind("/")]
            return re.search(body, left) is not None
        right = variables.get(rhs[1:], "") if rhs.startswith("$") else literal(rhs)
        return left == right if op == "==" else left != right
    match = re.fullmatch(r"\$(\w+)", text)
    if match:
        return variables.get(match.group(1), "") != ""
    raise SystemExit("unsupported rule clause: " + text)


for rule in rules:
    if "if" in rule and all(clause(c) for c in rule["if"].split("&&")):
        print("excluded" if rule.get("when", "on_success") == "never" else "included")
        break
else:
    print("excluded")
PY
}
