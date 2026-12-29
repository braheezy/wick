#!/usr/bin/env bash
# Run on a fresh Apple Silicon runner or in a private Homebrew prefix.
set -euo pipefail
[[ $(uname -m) == arm64 ]]
[[ ! -e "$(brew --cellar)/wick" ]] || { echo "Wick already installed in this prefix" >&2; exit 1; }
tap="$(brew --repository)/Library/Taps/braheezy/homebrew-tap"
formula=braheezy/tap/wick
tag=$GITHUB_REF_NAME
revision=$(git rev-parse HEAD)
root="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/releases/download/$tag"
mkdir -p "$(dirname "$tap")"
git clone --depth 1 --branch main https://github.com/braheezy/homebrew-tap.git "$tap"
file="$tap/Formula/wick.rb"
cp "$file" original.rb
python3 -I .github/homebrew/formula.py build "$tag" "$revision" > build.rb
if [[ ${1:-} == --local ]]; then
  # Rehearse before a remote tag exists. Use the exact committed source.
  git archive --format=tar.gz --prefix=wick/ -o source.tar.gz "$revision"
  source_sha=$(shasum -a 256 source.tar.gz | cut -d' ' -f1)
  awk -v path="$PWD/source.tar.gz" -v sha="$source_sha" '
    /^  url / { print "  url \"file://" path "\""; print "  sha256 \"" sha "\""; next }
    { print }
  ' build.rb > local.rb
  mv local.rb build.rb
fi
sed "s|$root|file://$PWD/dist|" build.rb > "$file"

brew install --no-ask --build-bottle "$formula"
if [[ ${1:-} == --local ]]; then
  # Ship the public source and resource URLs, never a path to the local checkout.
  python3 -I .github/homebrew/formula.py build "$tag" "$revision" > "$(brew --prefix "$formula")/.brew/wick.rb"
fi
brew bottle --no-rebuild --root-url="$root" "$formula"
bottles=(wick--*.bottle.tar.gz)
[[ ${#bottles[@]} == 1 && -f ${bottles[0]} ]]
bottle=${bottles[0]}

# Homebrew writes two hyphens locally but requests one from an HTTP host.
asset=${bottle/--/-}
mv "$bottle" "dist/$asset"
digest=$(shasum -a 256 "dist/$asset" | cut -d' ' -f1)
python3 -I .github/homebrew/formula.py build "$tag" "$revision" "$asset" "$digest" > candidate.rb
ruby -c candidate.rb
brew uninstall "$formula"
sed "s|$root|file://$PWD/dist|" candidate.rb > "$file"
brew install --no-ask --force-bottle "$formula"
brew test "$formula"
