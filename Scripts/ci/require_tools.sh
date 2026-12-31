#!/usr/bin/env bash
# 差分テストの照合に使うツールを揃える。hosted runner では Homebrew で入れ、self-hosted runner では失敗にする。
set -euo pipefail

if (($# == 0)); then
    echo "usage: $0 <tool> [...]" >&2
    exit 2
fi

missing=()
formulae=()  # 入っている tool は upgrade しない。Intel には bottle が無く、依存の build だけで数十分かかる。
for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 && continue
    missing+=("$tool")
    # command と Homebrew の formula の名前が違うものだけを読み替える。
    case "$tool" in
        7zz) formulae+=(sevenzip) ;;
        *) formulae+=("$tool") ;;
    esac
done

if ((${#missing[@]} > 0)); then
    # RUNNER_ENVIRONMENT は GitHub Actions が設定する。CI の外では未定義の誤りで止め、勝手に install しない。
    if [[ "$RUNNER_ENVIRONMENT" == self-hosted ]]; then
        printf 'error: self-hosted runner に必要なツールがありません: %s\n' "${missing[*]}" >&2
        exit 1
    fi
    brew install "${formulae[@]}"
fi
