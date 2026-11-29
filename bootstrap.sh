#!/usr/bin/env bash
# Fresh-Mac bootstrap: Homebrew, GitHub login, dotfiles, then APP-config (omp config and app data).
# Safe to rerun: each step skips what already exists.
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Asaki14/dotfiles/main/bootstrap.sh)"
set -euo pipefail

if ! xcode-select -p >/dev/null 2>&1; then
  xcode-select --install
  echo "Finish the Xcode Command Line Tools installer, then rerun this script." >&2
  exit 1
fi

if [ ! -x /opt/homebrew/bin/brew ]; then
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi
eval "$(/opt/homebrew/bin/brew shellenv)"

command -v gh >/dev/null || brew install gh
gh auth status >/dev/null 2>&1 || gh auth login --hostname github.com --git-protocol https --web
gh auth setup-git

dotfiles="$HOME/.local/share/dotfiles"
if [ ! -d "$dotfiles/.git" ]; then
  mkdir -p "$(dirname "$dotfiles")"
  git clone https://github.com/Asaki14/dotfiles.git "$dotfiles"
fi
git -C "$dotfiles" pull --ff-only
(cd "$dotfiles" && ./install.sh)

# omp config lives in ~/.omp, which omp may already have created.
mkdir -p "$HOME/.omp"
cd "$HOME/.omp"
if [ ! -d .git ]; then
  git init -q -b main
  git remote add origin https://github.com/Asaki14/APP-config.git
  git fetch -q origin
  git checkout -q -f -B main --track origin/main
else
  git pull --ff-only
fi
memory="$HOME/.omp/agent/extensions/memory-editor"
[ -d "$memory/.git" ] || git clone https://github.com/Asaki14/agent-memory-files.git "$memory"

bash "$HOME/.omp/apps/restore.sh"

echo "Done. Install Tern (it ships omp), then follow ~/.omp/apps/MANIFEST.md section 2."
