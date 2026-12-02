#!/bin/sh
# 6EID (Chrimson, a channelrhodopsin) explainer movie: five zigmol `movie` shots, Japanese
# captions and concatenation with ffmpeg. Usage (from the repo root, after `zig build -Doptimize=ReleaseFast`):
#   sh docs/examples/6eid_movie.sh out_dir        -> out_dir/6eid_chrimson.mp4 (25 s, 1280x720)
# Each shot is its own zigmol run because `movie` renders after the whole command line ran.
set -e
Z=./zig-out/bin/zigmol
D="$1"
SZ=1280x720
FPS=30
export ZIGMOL_NO_SETTINGS=1
BASE="set bg #0f141a; set shadows on; hide solvent; hide ligand; show protein cartoon; color /A #f08a7e; color /B #7b74f0"

# 1. overview: the dimer turns once
$Z 6eid --headless --size $SZ --cmd "$BASE; show :257 sticks; color :257 orange; view; zoom 1.15; movie $D/s1.mp4 turntable frames 150 fps $FPS" 2>&1 | grep -i 'movie:\|error'

# 2. one protomer, N->C rainbow over the seven helices, rocking
$Z 6eid --headless --size $SZ --cmd "$BASE; hide /B; color /A rainbow; show /A:257 sticks; color /A:257 white; set legend on; view /A; zoom 1.2; movie $D/s2.mp4 rock 50 frames 120 fps $FPS" 2>&1 | grep -i 'movie:\|error'

# 3. fly from the protomer into the retinal (LYR 257) pocket
$Z 6eid --headless --size $SZ --cmd "$BASE; hide /B; color /A lightgray; show /A:257 sticks; color /A:257 orange; glow /A:257; show (/A:257 :< 4.5) & protein & ~/A:257 sticks; color (/A:257 :< 4.5) & protein & ~/A:257 byelement; view /A; zoom 1.2; camera keyframe add; view /A:257; zoom 0.75; camera keyframe add; movie $D/s3.mp4 keyframes frames 120 fps $FPS" 2>&1 | grep -i 'movie:\|error'

# 4. the pocket: residues labelled, hydrogen bonds, slow rock
$Z 6eid --headless --size $SZ --cmd "$BASE; hide /B; color /A lightgray; show /A:257 sticks; color /A:257 orange; glow /A:257; show (/A:257 :< 4.5) & protein & ~/A:257 sticks; color (/A:257 :< 4.5) & protein & ~/A:257 byelement; label (/A:257 :< 4.0) & protein & ~/A:257 residues; select /A:257 :< 4.5; hbonds; select clear; view /A:257; zoom 0.75; movie $D/s4.mp4 rock 40 frames 150 fps $FPS" 2>&1 | grep -i 'movie:\|error'

# 5. surface with the membrane lipids (OLC), retinal glowing inside
$Z 6eid --headless --size $SZ --cmd "$BASE; show protein surface; color protein bychain; transparency protein 55; show :OLC sticks; color :OLC #d8c070; show :257 sticks; color :257 orange; glow :257; view; zoom 1.15; set scalebar on; movie $D/s5.mp4 turntable frames 150 fps $FPS" 2>&1 | grep -i 'movie:\|error'

FONT=/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc
cap() { # in out text
  ffmpeg -y -v error -i "$1" -vf "drawtext=fontfile=$FONT:text='$3':fontsize=34:fontcolor=white:box=1:boxcolor=black@0.45:boxborderw=14:x=(w-text_w)/2:y=h-text_h-40" -c:v libx264 -pix_fmt yuv420p -crf 20 "$2"
}
cap $D/s1.mp4 $D/c1.mp4 "6EID  チャネルロドプシン Chrimson（非対称単位の 2 分子、鎖 A と B）"
cap $D/s2.mp4 $D/c2.mp4 "7 本の膜貫通ヘリックス（N 末端 → C 末端を虹色で）"
cap $D/s3.mp4 $D/c3.mp4 "発色団レチナールは Lys257 にシッフ塩基で結合（LYR 257）"
cap $D/s4.mp4 $D/c4.mp4 "結合ポケット：4 Å 以内の残基と水素結合（破線）"
cap $D/s5.mp4 $D/c5.mp4 "分子表面と結晶中の脂質（OLC）。レチナールは膜の中央に埋まる"
printf "file 'c1.mp4'\nfile 'c2.mp4'\nfile 'c3.mp4'\nfile 'c4.mp4'\nfile 'c5.mp4'\n" > $D/list.txt
ffmpeg -y -v error -f concat -safe 0 -i $D/list.txt -c copy $D/6eid_chrimson.mp4
