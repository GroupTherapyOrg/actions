#!/usr/bin/env bash
# Conservative, never-brittle git-diff scope classifier (pure bash, zero Julia).
#
# Golden rule: false positives are safe; false negatives are forbidden.
# Any unknown path, workflow edit, Project.toml change, shallow clone without
# base SHA, push to default branch, or `[ci full]` marker sets run-all=true.

set -euo pipefail

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

glob_to_ere() {
  local p="$1" out="^" i=0 len=${#1} c nxt nxt2
  while (( i < len )); do
    c="${p:i:1}"
    if [[ "$c" == "*" ]]; then
      nxt="${p:i+1:1}"
      if [[ "$nxt" == "*" ]]; then
        nxt2="${p:i+2:1}"
        if [[ "$nxt2" == "/" ]]; then
          out+="(.*/)?"
          (( i += 3 ))
          continue
        else
          out+=".*"
          (( i += 2 ))
          continue
        fi
      else
        out+="[^/]*"
      fi
    else
      case "$c" in
        \.|\+|\?|\^|\$|\(|\)|\[|\]|\{|\}|\||\\) out+="\\$c" ;;
        *) out+="$c" ;;
      esac
    fi
    (( i += 1 ))
  done
  out+="\$"
  printf '%s' "$out"
}

compile_globs() {
  local raw="$1" item
  local -a parts=()
  IFS=',' read -r -a parts <<< "$raw"
  if (( ${#parts[@]} > 0 )); then
    for item in "${parts[@]}"; do
      item="$(trim "$item")"
      [[ -z "$item" ]] && continue
      glob_to_ere "$item"
      printf '\n'
    done
  fi
}

matches_ere_list() {
  local path="$1" list="$2" re
  [[ -z "$list" ]] && return 1
  while IFS= read -r re; do
    [[ -z "$re" ]] && continue
    if [[ "$path" =~ $re ]]; then
      return 0
    fi
  done <<< "$list"
  return 1
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  printf '"%s"' "$s"
}

main() {
  local event_name="${GITHUB_EVENT_NAME:-}"
  local force_raw="${GT_FORCE:-false}"
  local commit_msg="${GT_COMMIT_MESSAGE:-}"
  local base_ref
  base_ref="$(trim "${GT_BASE_REF:-}")"

  local raw_src="${GT_SRC_GLOBS:-src/**,assets/**,Project.toml,Manifest.toml}"
  local raw_docs="${GT_DOCS_GLOBS:-docs/**,README.md}"
  local raw_test="${GT_TEST_GLOBS:-test/**}"
  local raw_nb="${GT_NOTEBOOK_GLOBS:-test/notebooks/**/*.jl,notebooks/**/*.jl}"
  local raw_always=".github/workflows/**,Project.toml,Manifest.toml,docs/Project.toml,docs/Manifest.toml"

  local always_re src_re docs_re test_re nb_re
  always_re="$(compile_globs "$raw_always")"
  src_re="$(compile_globs "$raw_src")"
  docs_re="$(compile_globs "$raw_docs")"
  test_re="$(compile_globs "$raw_test")"
  nb_re="$(compile_globs "$raw_nb")"

  local lower_msg
  lower_msg="$(printf '%s' "$commit_msg" | tr '[:upper:]' '[:lower:]')"

  local run_all="false"
  if [[ "$force_raw" == "true" ]] || \
     [[ "$event_name" == "workflow_dispatch" || "$event_name" == "schedule" ]] || \
     [[ "$lower_msg" == *"[ci full]"* ]]; then
    run_all="true"
  fi

  local -a changed_files=()
  local reason=""
  local diff_out="" line=""

  if [[ "$run_all" == "true" ]]; then
    reason="forced or non-diff event (${event_name})"
  elif [[ -z "$base_ref" || "$base_ref" == "0000000000000000000000000000000000000000" ]]; then
    run_all="true"
    reason="no valid base commit available"
  else
    if diff_out="$(git -c core.quotePath=false diff --name-only "${base_ref}...HEAD" 2>/dev/null)"; then
      while IFS= read -r line; do
        line="${line%$'\r'}"
        line="$(trim "$line")"
        [[ -n "$line" ]] && changed_files+=("$line")
      done <<< "$diff_out"
      if (( ${#changed_files[@]} == 0 )); then
        run_all="true"
        reason="empty diff (conservative fallback)"
      fi
    elif diff_out="$(git -c core.quotePath=false diff --name-only "${base_ref}" HEAD 2>/dev/null)"; then
      while IFS= read -r line; do
        line="${line%$'\r'}"
        line="$(trim "$line")"
        [[ -n "$line" ]] && changed_files+=("$line")
      done <<< "$diff_out"
      if (( ${#changed_files[@]} == 0 )); then
        run_all="true"
        reason="empty diff"
      fi
    else
      run_all="true"
      reason="git diff unavailable (shallow checkout fallback)"
    fi
  fi

  local src_changed="false"
  local docs_changed="false"
  local tests_changed="false"
  local notebooks_changed="false"
  local changed_notebooks_json="["
  local first_nb=1

  if [[ "$run_all" == "false" ]] && (( ${#changed_files[@]} > 0 )); then
    local f matched
    for f in "${changed_files[@]}"; do
      if matches_ere_list "$f" "$always_re"; then
        run_all="true"
        reason="core config/workflow changed: ${f}"
        break
      fi
      matched="false"
      if matches_ere_list "$f" "$src_re"; then
        src_changed="true"
        matched="true"
      fi
      if matches_ere_list "$f" "$nb_re"; then
        notebooks_changed="true"
        if [[ "$first_nb" -eq 0 ]]; then
          changed_notebooks_json+=","
        fi
        changed_notebooks_json+="$(json_escape "$f")"
        first_nb=0
        matched="true"
      fi
      if matches_ere_list "$f" "$docs_re"; then
        docs_changed="true"
        matched="true"
      fi
      if matches_ere_list "$f" "$test_re"; then
        tests_changed="true"
        matched="true"
      fi
      if [[ "$matched" == "false" && "$f" != *.md && "$f" != .gitignore* ]]; then
        run_all="true"
        reason="unclassified file changed: ${f}"
        break
      fi
    done
  fi
  changed_notebooks_json+="]"

  if [[ "$run_all" == "true" ]]; then
    src_changed="true"
    docs_changed="true"
    tests_changed="true"
    notebooks_changed="true"
  fi

  local run_tests="false" run_e2e="false" run_docs="false" run_notebooks="false"
  if [[ "$run_all" == "true" || "$src_changed" == "true" || "$tests_changed" == "true" || "$notebooks_changed" == "true" ]]; then
    run_tests="true"
  fi
  if [[ "$run_all" == "true" || "$src_changed" == "true" || "$tests_changed" == "true" || "$docs_changed" == "true" ]]; then
    run_e2e="true"
  fi
  if [[ "$run_all" == "true" || "$src_changed" == "true" || "$docs_changed" == "true" || "$notebooks_changed" == "true" ]]; then
    run_docs="true"
  fi
  if [[ "$run_all" == "true" || "$src_changed" == "true" || "$notebooks_changed" == "true" ]]; then
    run_notebooks="true"
  fi

  local gh_out="${GITHUB_OUTPUT:-}"
  if [[ -n "$gh_out" ]]; then
    {
      printf 'run-all=%s\n' "$run_all"
      printf 'src-changed=%s\n' "$src_changed"
      printf 'docs-changed=%s\n' "$docs_changed"
      printf 'tests-changed=%s\n' "$tests_changed"
      printf 'notebooks-changed=%s\n' "$notebooks_changed"
      printf 'run-tests=%s\n' "$run_tests"
      printf 'run-e2e=%s\n' "$run_e2e"
      printf 'run-docs=%s\n' "$run_docs"
      printf 'run-notebooks=%s\n' "$run_notebooks"
      printf 'changed-notebooks-json=%s\n' "$changed_notebooks_json"
    } >> "$gh_out"
  else
    printf 'run-all=%s\n' "$run_all"
    printf 'src-changed=%s\n' "$src_changed"
    printf 'docs-changed=%s\n' "$docs_changed"
    printf 'tests-changed=%s\n' "$tests_changed"
    printf 'notebooks-changed=%s\n' "$notebooks_changed"
    printf 'run-tests=%s\n' "$run_tests"
    printf 'run-e2e=%s\n' "$run_e2e"
    printf 'run-docs=%s\n' "$run_docs"
    printf 'run-notebooks=%s\n' "$run_notebooks"
    printf 'changed-notebooks-json=%s\n' "$changed_notebooks_json"
  fi

  if [[ -z "$reason" ]]; then
    reason="${#changed_files[@]} files"
  fi
  printf '[grouptherapy/changed-scope] run-all=%s tests=%s e2e=%s docs=%s notebooks=%s (%s)\n' \
    "$run_all" "$run_tests" "$run_e2e" "$run_docs" "$run_notebooks" "$reason"
}

main "$@"
