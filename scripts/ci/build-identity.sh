#!/usr/bin/env bash
# Compute the build's unique identity from the SIGNED commit and write the build-identity predicate.
#
#   build-id = sha256( tree hash : commit sha : signer key fingerprint )
#
# The trust root (allowed_signers) is read from the BASE branch, never from the pull request itself,
# so a PR cannot add its own key to the list. An unsigned or untrusted commit does not fail the build:
# it is recorded as signatureVerified=false, and the promotion gate refuses to move it forward.
#
# GitHub's own merge commits are never signed by an attendee key. A merge commit is therefore accepted when one of its
# PARENTS is signed by a trusted key AND has exactly the same tree (the merge added nothing of its own): the content that is
# built is then byte-for-byte the content the trusted signer committed. A merge that changed anything stays unverified.
#
# Usage: build-identity.sh <out-predicate.json>
source "$(dirname "$0")/../lib/common.sh"
OUT="${1:?usage: build-identity.sh <out-predicate.json>}"

COMMIT="$(git rev-parse HEAD)"
TREE="$(tree_hash)"
BASE_REF="${GITHUB_BASE_REF:-${BASE_REF:-dev}}"
ALLOWED="${RUNNER_TEMP:-/tmp}/allowed_signers"

VERIFIED=false; PRINCIPAL=""; FINGERPRINT=""; SIGNED_COMMIT=""
verify_one() {   # verify_one <commit>: sets RESULT; true when signed by a key in allowed_signers
  RESULT="$(git -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$ALLOWED" verify-commit "$1" 2>&1)"
}
if git fetch --quiet --depth=1 origin "$BASE_REF" 2>/dev/null && git show FETCH_HEAD:.trust/allowed_signers > "$ALLOWED" 2>/dev/null; then
  if verify_one HEAD; then
    SIGNED_COMMIT="$COMMIT"
  else
    log "commit signature NOT verified: ${RESULT}"
    # a merge commit (made by GitHub, unsigned): look at its parents
    PARENTS="$(git cat-file commit HEAD | sed -n 's/^parent //p')"   # not rev-list: a shallow checkout hides the parents
    if [ "$(echo "$PARENTS" | wc -w)" -gt 1 ]; then
      git fetch --quiet --depth=2 origin "$COMMIT" 2>/dev/null || true
      for P in $PARENTS; do
        if [ "$(git rev-parse "${P}^{tree}" 2>/dev/null)" = "$TREE" ] && verify_one "$P"; then
          SIGNED_COMMIT="$P"; log "merge commit carries exactly the tree of ${P:0:12}, which is signed by a trusted key"; break
        fi
      done
    fi
  fi
  if [ -n "$SIGNED_COMMIT" ]; then
    VERIFIED=true
    PRINCIPAL="$(echo "$RESULT" | sed -n 's/.*Good "git" signature for \(.*\) with .* key .*/\1/p' | head -1)"
    FINGERPRINT="$(echo "$RESULT" | sed -n 's/.*key \(SHA256:[^ ]*\).*/\1/p' | head -1)"
  fi
else
  log "no .trust/allowed_signers on ${BASE_REF}: the commit cannot be verified"
fi

BUILD_ID="$(printf '%s:%s:%s' "$TREE" "$COMMIT" "$FINGERPRINT" | shasum -a 256 | cut -d' ' -f1)"

mkdir -p "$(dirname "$OUT")"
jq -n \
  --arg buildId "$BUILD_ID" --arg tree "$TREE" --arg commit "$COMMIT" \
  --arg signedCommit "$SIGNED_COMMIT" --argjson verified "$VERIFIED" --arg principal "$PRINCIPAL" --arg fingerprint "$FINGERPRINT" \
  --arg repository "${GITHUB_REPOSITORY:-local}" --arg ref "${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-local}}" \
  --arg run "${GITHUB_RUN_ID:-0}" --arg runNumber "${GITHUB_RUN_NUMBER:-0}" --arg actor "${GITHUB_ACTOR:-local}" \
  '{buildId:$buildId, tree:$tree, commit:$commit, signedCommit:$signedCommit, signatureVerified:$verified, signerPrincipal:$principal,
    signerFingerprint:$fingerprint, repository:$repository, ref:$ref, workflowRun:$run, runNumber:$runNumber, actor:$actor}' > "$OUT"

set_output build-id "$BUILD_ID"
set_output signature-verified "$VERIFIED"
