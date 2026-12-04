#!/usr/bin/env bash
# Fresh-Mac bootstrap: Homebrew, dotfiles, GitHub login, then APP-config (omp config and app data).
# Safe to rerun: each step skips what already exists.
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Asaki14/dotfiles/main/bootstrap.sh)"
set -euo pipefail

if ! xcode-select -p >/dev/null 2>&1; then
  xcode-select --install
  echo "Waiting for the Xcode Command Line Tools installer to finish..." >&2
  until xcode-select -p >/dev/null 2>&1; do sleep 10; done
fi

if [ ! -x /opt/homebrew/bin/brew ]; then
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi
eval "$(/opt/homebrew/bin/brew shellenv)"

command -v gh >/dev/null || brew install gh

dotfiles="$HOME/.local/share/dotfiles"
if [ ! -d "$dotfiles/.git" ]; then
  mkdir -p "$(dirname "$dotfiles")"
  git clone https://github.com/Asaki14/dotfiles.git "$dotfiles"
fi
git -C "$dotfiles" pull --ff-only || echo "dotfiles not updated; using the local checkout" >&2
(cd "$dotfiles" && ./install.sh)

# Log in only after install.sh: it replaces ~/.config/gh with the repo's gh/,
# which drops any hosts.yml written before it.
gh auth status >/dev/null 2>&1 || gh auth login --hostname github.com --git-protocol https --web
gh auth setup-git

# omp config lives in ~/.omp, which omp may already have created.
mkdir -p "$HOME/.omp"
cd "$HOME/.omp"
# Check for a commit, not .git, so a run that failed mid-setup resumes here.
if ! git rev-parse --verify -q HEAD >/dev/null 2>&1; then
  [ -d .git ] || git init -q -b main
  git remote get-url origin >/dev/null 2>&1 || git remote add origin https://github.com/Asaki14/APP-config.git
  git fetch -q origin
  git checkout -q -f -B main --track origin/main
else
  git pull --ff-only
fi
memory="$HOME/.omp/agent/extensions/memory-editor"
if [ -d "$memory/.git" ]; then
  git -C "$memory" pull --ff-only
else
  git clone https://github.com/Asaki14/agent-memory-files.git "$memory"
fi

bash "$HOME/.omp/apps/restore.sh"

echo "Done. Install Tern (it ships omp), then follow ~/.omp/apps/MANIFEST.md section 2."
