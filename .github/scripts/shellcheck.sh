#!/usr/bin/env bash
# Run ShellCheck on every tracked shell script, at warning level and above.
# A script counts when it has a shell extension or a shell shebang, so new
# scripts are covered without editing this file. zsh is included on purpose:
# ShellCheck rejects it (SC1071), which is better than skipping it silently.
#
#   SHELLCHECK=/path/to/shellcheck .github/scripts/shellcheck.sh
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

shebang='^#!.*[/[:space:]](ba|da|a|k|mk|z)?sh([[:space:]]|$)'
scripts=()
while IFS= read -r -d '' file; do
  [[ -f $file && ! -L $file ]] || continue
  case $file in
    *.sh | *.bash | *.dash | *.ksh | *.zsh | *.bats) scripts+=("$file") ;;
    *)
      first_line=
      IFS= read -r first_line 2>/dev/null <"$file" || true
      if [[ $first_line =~ $shebang ]]; then scripts+=("$file"); fi
      ;;
  esac
done < <(git ls-files -z)

if ((${#scripts[@]} == 0)); then
  echo "shellcheck: found no shell scripts; discovery is broken" >&2
  exit 1
fi

"${SHELLCHECK:-shellcheck}" --version
printf 'Checking %d scripts:\n' "${#scripts[@]}"
printf '  %s\n' "${scripts[@]}"
"${SHELLCHECK:-shellcheck}" --severity=warning -- "${scripts[@]}"
echo "shellcheck: pass"
