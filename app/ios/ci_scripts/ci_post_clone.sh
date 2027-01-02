#!/bin/bash
# Xcode Cloud post-clone script.
# Mirrors the setup steps of .github/workflows/ios-testflight.yml: Flutter 3.47.7,
# the Rust toolchain used by tooling/ios/phone-self-runner, the iSH build tools
# (llvm/lld, meson, ninja) and the prepared engine under app/ios/Engine.
set -euo pipefail

REPO="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../../.." && pwd)}"
cd "$REPO"
echo "ci_post_clone: repo=$REPO build=${CI_BUILD_NUMBER:-unknown}"
sw_vers || true
xcodebuild -version || true

export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
export DSH_IOS_ENGINE_WORK="$HOME/dsh-ios-engine-work"

FLUTTER_VERSION=3.47.7
FLUTTER_SHA256=dd9da574c3168460550117eb0e8dd0313ae934fabf64a82a6d557fff5fd1422e
FLUTTER_DIR="$HOME/flutter-ios-sdk"
FLUTTER="$FLUTTER_DIR/flutter/bin/flutter"

# 1. Flutter SDK
if [ ! -x "$FLUTTER" ]; then
  archive="$HOME/flutter_macos_arm64_${FLUTTER_VERSION}-stable.zip"
  curl -fsSL --retry 3 -o "$archive" \
    "https://storage.googleapis.com/flutter_infra_release/releases/stable/macos/flutter_macos_arm64_${FLUTTER_VERSION}-stable.zip"
  echo "$FLUTTER_SHA256  $archive" | shasum -a 256 -c -
  mkdir -p "$FLUTTER_DIR"
  unzip -q "$archive" -x 'flutter/bin/cache/artifacts/engine/android-*/*' -d "$FLUTTER_DIR"
  rm -f "$archive"
fi

# 2. Rust toolchain (rustup only; the pinned toolchain comes from rust-toolchain.toml)
if [ ! -x "$HOME/.cargo/bin/rustup" ]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o "$HOME/rustup-init.sh"
  sh "$HOME/rustup-init.sh" -y --profile minimal --default-toolchain none
fi

# 3. iSH build tools: llvm + lld from Homebrew, meson + ninja in a venv
if ! command -v ld.lld >/dev/null 2>&1; then
  brew install llvm lld
fi
LLVM_BIN="$(brew --prefix llvm)/bin"
LLD_BIN="$(brew --prefix lld)/bin"

if [ ! -x "$HOME/ish-tools/bin/meson" ] || [ ! -x "$HOME/ish-tools/bin/ninja" ]; then
  python3 -m venv "$HOME/ish-tools"
  "$HOME/ish-tools/bin/pip" install --quiet meson==1.7.2 ninja==1.11.1.4
fi

export PATH="$FLUTTER_DIR/flutter/bin:$HOME/.cargo/bin:$HOME/ish-tools/bin:$LLVM_BIN:$LLD_BIN:$PATH"

# Xcode Run Script phases do not inherit this PATH; hand it over through a file
# that tooling/ios/embed-engine.sh sources when it exists.
{
  printf 'export PATH=%s\n' "$PATH"
  printf 'export DSH_IOS_ENGINE_WORK=%s\n' "$DSH_IOS_ENGINE_WORK"
} > "$HOME/dsh-ios-env.sh"

# 4. Engine, Flutter dependencies, phone native library
bash tooling/ios/prepare-engine.sh
ls -la app/ios/Engine

python3 app/tool/l10n_merge.py --no-gen
cd app
"$FLUTTER" --version
"$FLUTTER" pub get --enforce-lockfile
"$FLUTTER" gen-l10n
cd ..

(cd tooling/ios/phone-self-runner && rustup toolchain install && cargo --version)
bash tooling/ios/build-phone-self-runner.sh

cd app
"$FLUTTER" build ios --release --no-codesign --config-only
cd ..

# 5. App Store validation rejects bundled scripts that start with a shebang
files=$(grep -rIl '^#!' app/assets runtime/agent-host 2>/dev/null | grep -E '\.(py|js|mjs|cjs|sh)$' || true)
if [ -n "$files" ]; then
  echo "$files"
  for f in $files; do
    sed -i '' '1{/^#!/d;}' "$f" || true
  done
fi
find app/assets -type f -exec chmod a-x {} + 2>/dev/null || true
echo "remaining shebang files: $(grep -rIl '^#!' app/assets runtime/agent-host 2>/dev/null | grep -E '\.(py|js|mjs|cjs|sh)$' | wc -l | tr -d ' ')"

# 6. Keep the build number Xcode Cloud assigned
if [ -n "${CI_BUILD_NUMBER:-}" ] && [ -f app/ios/Flutter/Generated.xcconfig ]; then
  sed -i '' "s/^FLUTTER_BUILD_NUMBER=.*/FLUTTER_BUILD_NUMBER=${CI_BUILD_NUMBER}/" app/ios/Flutter/Generated.xcconfig
  grep -E '^FLUTTER_BUILD_(NAME|NUMBER)=' app/ios/Flutter/Generated.xcconfig
fi

echo "ci_post_clone: done"
