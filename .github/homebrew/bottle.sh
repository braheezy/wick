#!/usr/bin/env bash
# Run on a fresh Apple Silicon runner with no existing Wick tap or install.
set -euo pipefail
[[ $(uname -m) == arm64 ]]
tap="$(brew --repository)/Library/Taps/braheezy/homebrew-tap"
formula=braheezy/tap/wick
tag=$GITHUB_REF_NAME
revision=$(git rev-parse HEAD)
root="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/releases/download/$tag"
mkdir -p "$(dirname "$tap")"
git clone --depth 1 --branch main https://github.com/braheezy/homebrew-tap.git "$tap"
file="$tap/Formula/wick.rb"
cp "$file" original.rb
python3 -I .github/homebrew/formula.py build "$tag" "$revision" | sed "s|$root|file://$PWD/dist|" > "$file"

brew install --build-bottle "$formula"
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
brew install --force-bottle "$formula"
brew test "$formula"
