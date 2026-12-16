#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

fail() { echo "FAIL: $*" >&2; exit 1; }

cursor_only_terms=(
  '`Task`|\bTask (tool|subagent|call)'
  'AskQuestion'
  'subagent_type'
  'generalPurpose'
  'readonly: (true|false)'
  'environment: "(cloud|local)"'
  'cloud_base_branch'
  'run_in_background'
  'file_attachments'
  '`resume`'
  'inherit-parent'
  'pstack-models\.mdc'
  '\.cursor/rules'
  'agent-transcripts'
  'always-applied rule'
  '\b(claude|grok|gpt|gemini|composer|kimi|glm)-[a-z0-9.-]*-(low|medium|high|xhigh|max)(-fast)?\b'
  '[Cc]loud [Aa]gents?\b|[Cc]loud VMs?\b|Cursor [Aa]utomations?'
  '(^|[^a-z])/loop\b|/in-cloud'
  'option\+enter|alt\+enter|[Cc]ustom [Mm]odes?\b'
  '/add-plugin|cursor-team-kit|Grok Bot'
  "create-skill|Cursor's (built-in|own)|restart Cursor|Cursor restart|Cursor Projects?\\b"
)
pattern=$(IFS='|'; echo "${cursor_only_terms[*]}")
scan() { git ls-files -z -- p3stack team-kit | xargs -0 grep -I "$@" -E "$pattern" -- || true; }
with_terms() { scan -l | sort; }

if [[ "${1:-}" == "--terms" ]]; then
  scan -n
  exit 0
fi

for f in scripts/subtrees.txt scripts/removed.txt scripts/unported.txt scripts/ported.txt scripts/kept.txt; do
  git ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || fail "$f is not committed"
done

manifests=(
  p3stack/plugin.json p3stack/.claude-plugin/plugin.json p3stack/.cursor-plugin/plugin.json
  team-kit/plugin.json team-kit/.claude-plugin/plugin.json team-kit/.cursor-plugin/plugin.json
)
marketplaces=(.claude-plugin/marketplace.json .cursor-plugin/marketplace.json .agents/plugins/marketplace.json)
for f in "${manifests[@]}" "${marketplaces[@]}"; do
  [[ -f "$f" ]] || fail "$f is missing"
  python3 -m json.tool "$f" >/dev/null 2>&1 || fail "$f is not valid JSON"
done
for f in "${manifests[@]}"; do
  python3 -c 'import json,sys; sys.exit("version" in json.load(open(sys.argv[1])))' "$f" ||
    fail "$f sets a version. Leave it out so each commit to main counts as an update."
  folder=${f%%/*}
  want=p3stack
  [[ "$folder" == team-kit ]] && want=p3stack-team-kit
  got=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$f")
  [[ "$got" == "$want" ]] || fail "$f is named $got, not $want"
done

package=package.json
python3 -m json.tool "$package" >/dev/null 2>&1 || fail "$package is missing or not valid JSON"
python3 -c 'import json,sys; sys.exit("version" in json.load(open(sys.argv[1])))' "$package" ||
  fail "$package sets a version. Leave it out so each commit to main counts as an update."
got=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$package")
[[ "$got" == p3stack ]] || fail "$package is named $got, not p3stack"
for skill in p3stack/skills/*/SKILL.md team-kit/skills/*/SKILL.md; do
  [[ $(head -1 "$skill" | tr -d '\r') == --- ]] || fail "$skill has no frontmatter, so the OpenCode plugin can't load it"
done

bash -n install.sh || fail "install.sh has a syntax error"
[[ -x install.sh ]] || fail "install.sh is not executable"
node --check cli/bin/p3stack.mjs || fail "cli/bin/p3stack.mjs has a syntax error"
[[ -x cli/bin/p3stack.mjs ]] || fail "cli/bin/p3stack.mjs is not executable"

hook=p3stack/hooks/session-start
[[ -x "$hook" ]] || fail "$hook is missing or not executable"
out=$("$hook") || fail "$hook exited nonzero"
[[ "$out" != *@P3STACK_ROOT@* ]] || fail "$hook left @P3STACK_ROOT@ unexpanded"
mode=$(grep -oE '[^`]*/skills/poteto-mode/SKILL\.md' <<<"$out" | head -1)
[[ -f "$mode" ]] || fail "$hook points at a missing file: $mode"
# Antigravity reads hooks.json at the plugin root and parses the hook's stdout as JSON.
python3 -m json.tool p3stack/hooks.json >/dev/null 2>&1 || fail "p3stack/hooks.json is missing or not valid JSON"
injected=$(cd p3stack && ./hooks/session-start --antigravity | python3 -c 'import json,sys; print(json.load(sys.stdin)["injectSteps"][0]["systemMessage"]["systemMessage"])') ||
  fail "$hook --antigravity didn't print the injectSteps JSON Antigravity reads"
[[ "$injected" == "$out" ]] || fail "$hook --antigravity injects different text from $hook"

# The Agent Skills spec requires a skill's name to match its folder. Claude Code lists a skill by its name, so one that breaks the rule can't run.
skill_names=$(git ls-files -z -- ':(glob)p3stack/skills/*/SKILL.md' ':(glob)team-kit/skills/*/SKILL.md' | python3 -c '
import re, sys
for path in sys.stdin.read().split("\0")[:-1]:
    folder = path.split("/")[-2]
    if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", folder) or len(folder) > 64:
        print(f"{folder} is not lowercase words joined by hyphens, at most 64 characters")
        continue
    try:
        lines = open(path, encoding="utf-8-sig").read().splitlines()
    except (OSError, UnicodeDecodeError) as e:
        print(f"{path} can\x27t be read as UTF-8: {e}")
        continue
    if not lines or lines[0] != "---" or "---" not in lines[1:]:
        print(f"{path} has no frontmatter")
        continue
    block = lines[1:lines.index("---", 1)]
    name = next((l[5:].strip() for l in block if l.startswith("name:")), "")
    if len(name) >= 2 and name[0] == name[-1] and name[0] in "\"\x27":
        name = name[1:-1]
    if name != folder:
        print(f"{path} is named \"{name}\", not its folder name {folder}")
')
[[ -z "$skill_names" ]] || fail "$skill_names"

while read -r there blob here what || [[ -n "$there" ]]; do
  [[ -z "$there" || "$there" == \#* ]] && continue
  [[ "$blob" =~ ^[0-9a-f]{40}$ && -f "$here" && -n "$what" ]] ||
    fail "scripts/ported.txt line for $there needs an upstream path, a 40-character blob hash, a p3stack file that exists, and what that file ports"
done <scripts/ported.txt

while IFS=$'\t' read -r file text || [[ -n "$file" ]]; do
  [[ -z "$file" || "$file" == \#* ]] && continue
  [[ -n "$text" ]] || fail "scripts/kept.txt line for $file needs a tab and the text to keep"
  grep -qF -- "$text" "$file" 2>/dev/null ||
    fail "$file lost text that p3stack changed from upstream on purpose. Put it back, keeping any other upstream change around it:
  $text"
done <scripts/kept.txt

command -v node >/dev/null || fail "node is required to check the docs"
if ! docs=$(node scripts/check-docs.mjs); then
  drift=$(grep '^FAIL' <<<"$docs") || fail "scripts/check-docs.mjs crashed. Its error is above."
  fail "README.md or the guide drifted from the tree:
$drift"
fi

while IFS= read -r prefix; do
  [[ -z "$prefix" ]] && continue
  [[ -z "$(git ls-files -- "$prefix")" ]] ||
    fail "$prefix is listed in scripts/removed.txt but came back. Run git rm -r $prefix."
done <scripts/removed.txt

listed=$(grep -v '^$' scripts/unported.txt | sort || true)
for f in $listed; do
  [[ -f "$f" ]] || fail "scripts/unported.txt lists $f, which doesn't exist. Drop the line."
done
regained=$(comm -23 <(with_terms) <(printf '%s\n' "$listed" | grep -v '^$' || true))
[[ -z "$regained" ]] || fail "Cursor-only terms in ported files. Port them to T3 Code (scripts/check.sh --terms):
$(sed 's/^/  /' <<<"$regained")"
finished=$(comm -13 <(with_terms) <(printf '%s\n' "$listed" | grep -v '^$' || true))
[[ -z "$finished" ]] || fail "These files are fully ported. Drop them from scripts/unported.txt:
$(sed 's/^/  /' <<<"$finished")"

base=$(git merge-base origin/main HEAD) || fail "origin/main is missing, so the check can't tell which subtree lines came from upstream. Run git fetch origin."
invented=""
invented_files=()
while read -r here there; do
  [[ -z "$here" ]] && continue
  split_merge=$(git rev-list --merges -1 "$base..HEAD" \
    --grep="^Merge cursor/plugins $there into $here\$" --grep="^Add $here from cursor/plugins $there\$")
  while IFS= read -r -d '' f; do
    lines=$(grep -nvxF -f <(git show "$base:$f" 2>/dev/null; [[ -z "$split_merge" ]] || git show "$split_merge^2:${f#"$here"/}" 2>/dev/null) \
      <(git show "HEAD:$f") | grep -v '^[0-9]*:[[:space:]]*$' || true)
    [[ -z "$lines" ]] && continue
    invented_files+=("$f")
    invented+="  $f"$'\n'"$(sed 's/^/    /' <<<"$lines")"$'\n'
  done < <(git diff -z --name-only --diff-filter=d "$base" HEAD -- "$here")
done <scripts/subtrees.txt
if [[ -n "$invented" ]]; then
  report="These subtree lines are in neither upstream's split nor origin/main, so this branch wrote them:
${invented%$'\n'}
The pull request body needs a line \"- \`<file>\`: <reason>\" for each file."
  if [[ -z "${PR_BODY+set}" ]]; then
    echo "$report" >&2
  else
    unexplained=""
    for f in "${invented_files[@]}"; do
      tr -d '\r' <<<"$PR_BODY" | awk -v p="- \`$f\`: " 'index($0, p) == 1 && length($0) > length(p) { found = 1 } END { exit !found }' ||
        unexplained+=$'\n'"  $f"
    done
    [[ -z "$unexplained" ]] || fail "$report
These files have no reason in the body:$unexplained"
  fi
fi

# npm ships cli/ with a copy of install.sh, so a change to either reaches users only through a new published version.
if [[ -n "$(git diff --name-only "$base" HEAD -- install.sh cli/bin)" ]]; then
  version_of() { python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["version"])'; }
  [[ "$(git show "$base:cli/package.json" | version_of)" != "$(version_of <cli/package.json)" ]] ||
    fail "install.sh or cli/bin changed, so bump the version in cli/package.json. npm users run the published copy."
fi

left=$(grep -c . <<<"$listed" || true)
echo "p3stack checks pass ($left files left to port)"
