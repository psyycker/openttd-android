#!/bin/bash
# Last step of .woodpecker/android.yaml (runs whatever the build's outcome): tells the maintainer on Discord through the home server's OpenClaw.
# Success goes to the main chat, a failure to the errors channel. Never fails the pipeline.
# The local backend gives each step a throwaway $HOME; everything this build needs (gh login, gradle and vcpkg caches, the JDK, the SDK) is in the real one.
HOME="$(getent passwd "$(id -un)" | cut -d: -f6)"; export HOME
RESULT="$HOME/.cache/openttd-ci/last-result.txt"
export PATH="$HOME/.npm-global/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
WHAT="${CI_PIPELINE_EVENT:-?} ${CI_COMMIT_TAG:-${CI_COMMIT_BRANCH:-?}} ${CI_COMMIT_SHA:0:7}"
get() { sed -n "s/^$1=//p" "$RESULT" 2>/dev/null | head -1; }

if [ "${CI_PIPELINE_STATUS:-failure}" = success ]; then
  CH="channel:1561760187306737677"
  if [ -f "$RESULT" ]; then
    case "$(get published)" in
      yes) MSG="🚀 [woodpecker] OpenTTD Touch $(get kind) $(get version) is published: $(get url)" ;;
      dry-run) MSG="🧪 [woodpecker] OpenTTD Touch $(get kind) $(get version) built; publishing was a dry run" ;;
      *) MSG="✅ [woodpecker] OpenTTD Touch test build $(get version) finished (not published): $(get apk)" ;;
    esac
  else
    exit 0   # nothing was built (e.g. a push to a branch other than main)
  fi
else
  CH="channel:1561789600702275677"
  MSG="❌ [woodpecker] OpenTTD Android build failed ($WHAT). ${CI_PIPELINE_URL:-}"
fi
openclaw message send --channel discord --account default --target "$CH" --message "$MSG" >/dev/null 2>&1 || echo "could not send the Discord message"
exit 0
