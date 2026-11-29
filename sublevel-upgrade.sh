#!/usr/bin/env bash
# ============================================================================
# sublevel-upgrade.sh — Nâng sublevel kernel 5.10.y (vendor Xiaomi) lên mức mục tiêu
# bằng chuỗi stable patch chính thức của kernel.org.
#
# Cách chạy (trong thư mục gốc của kernel source):
#   bash sublevel-upgrade.sh 236
#
# XỬ LÝ Makefile (điểm mấu chốt):
#   Patch inc của kernel.org có hunk đầu của Makefile kỳ vọng "SUBLEVEL = 0"
#   (đặc thù cây stable: SUBLEVEL reset về 0 giữa 2 bản release) → hunk này
#   LUÔN reject trên cây vendor. Script vì vậy:
#     - lọc bỏ hunk đầu tiên của Makefile (chỉ chứa SUBLEVEL/NAME — hình thức),
#     - giữ nguyên các hunk Makefile còn lại (fix build-system thật sự cần),
#     - tự bump "SUBLEVEL = <n>" sau mỗi patch thành công.
#
# HAI CHẾ ĐỘ:
# 1) LOCAL (mặc định — nghiêm ngặt): dừng ngay khi có reject để resolve tay,
#    tự git commit sau mỗi patch. Idempotent (đọc SUBLEVEL từ Makefile).
# 2) CI / ONE-SHOT:
#      TOLERATE_REJECTS=1   bỏ qua hunk reject, nhưng:
#        MAX_REJECTS=<n>    tối đa n hunk được bỏ qua (mặc định 15, =0: cấm).
#      FORCE_SUBLEVEL=1      ép SUBLEVEL đúng mục tiêu sau khi xong (fallback).
#      SKIP_COMMIT=1        không git commit từng patch.
#    Mọi reject được ghi vào .sublevel-logs/REJECTS.txt — đọc trước khi flash.
#
# Yêu cầu: patch, curl, xz, awk, (git nếu auto-commit)
# ============================================================================
set -uo pipefail

TARGET="${1:-236}"                      # sublevel đích
BASE=5.10                               # dòng kernel
KDIR="${KDIR:-$PWD}"                    # thư mục kernel source
AUTO_COMMIT="${AUTO_COMMIT:-1}"
TOLERATE_REJECTS="${TOLERATE_REJECTS:-0}"
MAX_REJECTS="${MAX_REJECTS:-15}"
FORCE_SUBLEVEL="${FORCE_SUBLEVEL:-0}"
LOGDIR="$KDIR/.sublevel-logs"
REJECT_REPORT="$LOGDIR/REJECTS.txt"

for c in patch curl xz awk; do
  command -v "$c" >/dev/null 2>&1 || { echo "[!] Thiếu lệnh '$c'. Cài rồi chạy lại."; exit 1; }
done

mkdir -p "$LOGDIR"
cd "$KDIR" || exit 1

[ "$TOLERATE_REJECTS" = "1" ] && AUTO_COMMIT=0

read_sublevel() {
  awk -F'[ =]+' '/^SUBLEVEL *=/ { print $2; exit }' Makefile
}

set_sublevel() {  # $1 = giá trị mới
  sed -i "s/^SUBLEVEL = .*/SUBLEVEL = $1/" Makefile
}

# ---- Bộ lọc: bỏ hunk ĐẦU TIÊN của section Makefile, giữ mọi thứ khác ----
FILTER_AWK='
/^diff --git a\/Makefile b\/Makefile$/ { inmk = 1; nbuf = 0; hunks = 0; add($0); next }
/^diff --git/ && inmk { flush(); inmk = 0; print; next }
inmk { add($0); if ($0 ~ /^@@/) hunks++; next }
{ print }
END { if (inmk) flush() }
function add(l) { nbuf++; buf[nbuf] = l }
function flush(  i, h) {
  if (hunks < 2) return               # section chỉ có hunk version -> bỏ cả section
  h = 0
  for (i = 1; i <= nbuf; i++) {
    if (buf[i] ~ /^@@/) h++
    if (h == 0 || h >= 2) print buf[i]
  }
}'

CUR="$(read_sublevel)"
if [ -z "$CUR" ]; then
  echo "[!] Không đọc được SUBLEVEL từ Makefile — có chắc đây là kernel 5.10?"
  exit 1
fi
echo "[*] SUBLEVEL hiện tại: $CUR | Mục tiêu: $TARGET"
if [ "$TOLERATE_REJECTS" = "1" ]; then
  echo "[*] Chế độ CI: TOLERATE_REJECTS=1, ngưỡng MAX_REJECTS=$MAX_REJECTS"
  : > "$REJECT_REPORT"
fi

if [ "$CUR" -ge "$TARGET" ]; then
  echo "[OK] Đã ở $BASE.$CUR (>= $TARGET). Không cần làm gì."
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

TOTAL_REJ=0
FAILED_PATCHES=0

for v in $(seq $((CUR + 1)) "$TARGET"); do
  P="$TMP/patch-$BASE.$v.xz"
  LOG="$LOGDIR/$v.log"
  PREV=$((v - 1))
  echo ">>> Áp dụng stable $BASE.$v  ($PREV -> $v)"

  if ! curl -fsSLo "$P" "https://cdn.kernel.org/pub/linux/kernel/v5.x/patch-$BASE.$v.xz"; then
    echo "[!] Không tải được patch-$BASE.$v.xz — kiểm tra mạng / sublevel tồn tại."
    exit 1
  fi

  if xzcat "$P" | awk "$FILTER_AWK" | patch -p1 --forward --batch --no-backup-if-mismatch >"$LOG" 2>&1; then
    set_sublevel "$v"
    if [ "$AUTO_COMMIT" = "1" ] && [ -d .git ]; then
      git add -A
      git commit -qm "stable: bump $BASE.$v" --allow-empty
    fi
    continue
  fi

  RC=$?
  if [ "$RC" -ge 2 ]; then
    set_sublevel "$PREV"
    echo "[!] Lỗi nghiêm trọng khi áp patch $BASE.$v (rc=$RC) — xem $LOG"
    exit "$RC"
  fi

  # ---- có hunk bị reject (rc=1) ----
  set_sublevel "$PREV"   # tạm phục hồi; sẽ bump lại nếu chọn bỏ qua

  if [ "$TOLERATE_REJECTS" != "1" ]; then
    echo
    echo "[!] Patch $BASE.$v BỊ REJECT — dừng để xử lý thủ công (xem log: $LOG)"
    echo "[!] Các file .rej cần resolve:"
    find . -name '*.rej' -not -path './.git/*' | sed 's|^\./|    |'
    echo
    echo "    Cách resolve (nguyên tắc):"
    echo "    1) Mở file .rej, đối chiếu file gốc với upstream $BASE.$v (git.kernel.org)"
    echo "    2) Hunk đụng code thuần upstream  -> lấy phía UPSTREAM."
    echo "    3) Hunk đụng code vendor (techpack/, drivers/ riêng của Qualcomm) -> GIỮ vendor, chèn hunk phía trên/dưới."
    echo "    4) Xóa hết *.rej và *.orig, chạy lại script — nó tiếp tục từ patch kế tiếp."
    exit 2
  fi

  # ---- chế độ CI: ghi nhận hunk bị bỏ qua, vẫn coi patch "đã áp" ----
  HUNKS=0
  REJ_LIST=""
  while IFS= read -r r; do
    [ -z "$r" ] && continue
    h=$(grep -c '^@@' "$r" 2>/dev/null) || h=0
    HUNKS=$((HUNKS + h))
    REJ_LIST="${REJ_LIST}    $r"$'\n'
  done < <(find . -name '*.rej' -not -path './.git/*')

  TOTAL_REJ=$((TOTAL_REJ + HUNKS))
  FAILED_PATCHES=$((FAILED_PATCHES + 1))
  {
    echo "### Patch $BASE.$v — $HUNKS hunk bị từ chối:"
    echo "$REJ_LIST"
  } >> "$REJECT_REPORT"

  find . -name '*.rej'  -not -path './.git/*' -delete
  find . -name '*.orig' -not -path './.git/*' -delete

  echo "    [CẢNH BÁO] $BASE.$v: $HUNKS hunk bị bỏ qua (lũy kế: $TOTAL_REJ)"
  if [ "$TOTAL_REJ" -gt "$MAX_REJECTS" ]; then
    echo
    echo "[X] Vượt ngưỡng cho phép: $TOTAL_REJ hunk bị bỏ qua > MAX_REJECTS=$MAX_REJECTS."
    echo "[X] Có thể thiếu fix quan trọng -> DỪNG. Chi tiết: $REJECT_REPORT"
    echo "[X] Lời khuyên: chạy local (bỏ TOLERATE_REJECTS) để resolve từng reject."
    exit 3
  fi

  # vượt ngưỡng kiểm tra -> các hunk còn lại đã áp, coi như đã qua sublevel này
  set_sublevel "$v"
done

# ---- ép SUBLEVEL nếu chưa đúng (fallback) ----
CUR="$(read_sublevel)"
if [ "$CUR" != "$TARGET" ]; then
  if [ "$FORCE_SUBLEVEL" = "1" ] && [ "$CUR" -lt "$TARGET" ]; then
    set_sublevel "$TARGET"
    echo "[i] Đã ép SUBLEVEL $CUR -> $TARGET trong Makefile"
  else
    echo "[!] SUBLEVEL=$CUR vẫn khác mục tiêu $TARGET"
    exit 1
  fi
fi

echo
echo "[OK] Hoàn tất: kernel đã ở $BASE.$TARGET"
if [ "$TOTAL_REJ" -gt 0 ]; then
  echo "[!!!] CẢNH BÁO: đã bỏ qua $TOTAL_REJ hunk qua $FAILED_PATCHES patch."
  echo "[!!!] Danh sách chi tiết: $REJECT_REPORT — HÃY ĐỌC trước khi flash lâu dài."
  echo "[!!!] Muốn tuyệt đối: chạy local và resolve từng reject."
fi
