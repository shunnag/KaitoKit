#!/usr/bin/env bash
# LHA golden の 2 件が実際に走ったことを xctest の log で確かめる。
# 名前の変更で filter に一致しなくなったり、TZ が違って skip されたりしても緑にしない。
set -euo pipefail

if (($# != 1)); then
    echo "usage: $0 <xctest-log>" >&2
    exit 2
fi

for marker in 'LHA-GOLDEN Step0=31 TZ=Asia/Tokyo' 'LHA-GOLDEN existing=3 TZ=Asia/Tokyo'; do
    if ! grep -qF "$marker" "$1"; then
        printf 'error: LHA golden の実行記録がありません: %s\n' "$marker" >&2
        exit 1
    fi
done
