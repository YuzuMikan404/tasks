#!/usr/bin/env bash
# One failure issue, identified by label + exact title, body updated in
# place. A comment (and owner mention) is added only when the failing
# version changes, so a daily failure does not spam 40+ comments while
# still being impossible to miss. Search failures are fatal, never
# treated as "no existing issue".
set -euo pipefail

title="Upstream update needs manual attention"
label="upstream-update-failure"
owner="${GITHUB_REPOSITORY%%/*}"
run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
version="${VERSION:-unknown}"
marker="<!-- upstream-update-failure version=$version -->"
body="$(printf '%s\nAutomatic desktop update %s failed. @%s\n\nprepare: %s\nmaintenance: %s\nSQLite natives: %s\ndesktop jars: %s\nWindows MSI: %s\nWindows MSIX/ZIP: %s\nLinux matrix: %s\nAppImages: %s\npublish: %s\n\nEvent: %s\nRun: %s (attempt %s)\n' \
  "$marker" "$version" "$owner" \
  "${PREPARE_RESULT:-unknown}" "${MAINTENANCE_RESULT:-unknown}" \
  "${SQLITE_NATIVES_RESULT:-unknown}" "${DESKTOP_JAR_RESULT:-unknown}" \
  "${WINDOWS_RESULT:-unknown}" "${WINDOWS_BUNDLE_RESULT:-unknown}" \
  "${LINUX_RESULT:-unknown}" "${APPIMAGE_RESULT:-unknown}" \
  "${PUBLISH_RESULT:-unknown}" "${GITHUB_EVENT_NAME:-unknown}" \
  "$run_url" "${GITHUB_RUN_ATTEMPT:-1}")"

gh label create "$label" --repo "$GITHUB_REPOSITORY" \
  --description "Automatic upstream desktop update is failing" \
  --color B60205 --force >/dev/null

existing_json="$(gh api --paginate \
  "repos/$GITHUB_REPOSITORY/issues?state=open&labels=$label&per_page=100" |
  jq -s '[.[][] | select(.pull_request == null)]')"
existing="$(jq -r --arg title "$title" \
  '[.[] | select(.title == $title)] | sort_by(.number) | .[0].number // empty' \
  <<< "$existing_json")"

if [ -n "$existing" ]; then
  previous_body="$(jq -r --argjson number "$existing" \
    '.[] | select(.number == $number) | .body' <<< "$existing_json")"
  case "$previous_body" in
    *"$marker"*) echo "Failure issue #$existing updated (same version $version)." ;;
    *) gh issue comment "$existing" --repo "$GITHUB_REPOSITORY" \
         --body "Still failing, now on upstream $version. Run: $run_url" >/dev/null
       echo "Failure issue #$existing updated and commented (version $version)." ;;
  esac
  gh issue edit "$existing" --repo "$GITHUB_REPOSITORY" --body "$body" >/dev/null
  gh issue edit "$existing" --repo "$GITHUB_REPOSITORY" \
    --add-assignee "$owner" >/dev/null || true
else
  gh issue create --repo "$GITHUB_REPOSITORY" --title "$title" \
    --label "$label" --assignee "$owner" --body "$body"
fi
