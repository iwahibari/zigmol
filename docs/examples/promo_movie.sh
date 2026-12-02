#!/bin/sh
# zigmol showreel: six headless `movie` shots on different structures, captions (English +
# Japanese + the command line that made the shot) and an end card, joined with ffmpeg.
# Usage (repo root, after `zig build -Doptimize=ReleaseFast`; fetches 3J3Q, 1AON, 4HHB,
# AF-P04637, PubChem aspirin into ~/.cache/zigmol/pdb):
#   sh docs/examples/promo_movie.sh out_dir      -> out_dir/zigmol_showreel.mp4 (~30 s, 1280x720)
set -e
Z=./zig-out/bin/zigmol
D="$1"
mkdir -p "$D"
SZ=1280x720
FPS=30
export ZIGMOL_NO_SETTINGS=1
LOOK="set bg #0f141a; set shadows on"

shot() { # n structure commands
  n=$1; st=$2; cmd=$3
  # the command line as shown in the shot: output paths shortened, wrapped at 120 columns
  printf '%s\n' "$cmd" | sed "s|$D/||g" | fold -s -w 120 | sed 's/ *$//' > "$D/cmd$n.txt"
  $Z "$st" --headless --size $SZ --cmd "$LOOK; $cmd" 2>&1 | grep -i 'movie:\|error' || true
}

# 1. HIV-1 capsid, 2.4 million atoms: from the whole particle into the hexamer lattice
shot 1 3j3q "show spheres; color bychain; set ao on; set lighting soft; view; zoom 1.1; camera keyframe add; zoom 2.3; turn y 25; camera keyframe add; movie $D/s1.mp4 keyframes frames 150 fps $FPS"

# 2. GroEL/GroES: shadows, ambient occlusion, outlines on 58,000 atoms
shot 2 1aon "set ao on; set outline on; hide solvent; hide ligand; color bychain; view; turn x 70; zoom 1.15; movie $D/s2.mp4 rock 40 frames 120 fps $FPS"

# 3. hemoglobin: transparent surface by chain, the four hemes glowing; a slow push-in while turning
shot 3 4hhb "hide solvent; show protein surface; color protein bychain; transparency protein 60; show ligand sticks; color ligand byelement; glow ligand; view; camera keyframe add; turn y 60; zoom 1.45; camera keyframe add; movie $D/s3.mp4 keyframes frames 150 fps $FPS"

# 4. AlphaFold p53 by pLDDT: the folded core and the disordered tails
shot 4 af:P04637 "color plddt; set legend on; view; zoom 1.1; movie $D/s4.mp4 rock 35 frames 120 fps $FPS"

# 5. B-DNA with base ladders
shot 5 tests/fixtures/1bna.pdb "hide solvent; color bychain; view; turn x 90; zoom 1.1; movie $D/s5.mp4 turntable frames 120 fps $FPS"

# 6. a small molecule from PubChem
shot 6 pubchem:aspirin "show ballstick; color byelement; view; zoom 0.8; movie $D/s6.mp4 turntable frames 90 fps $FPS"

CJK=/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc
MONO=/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf
cap() { # n english japanese
  n=$1
  printf '%s' "$2" > "$D/en$n.txt"
  printf '%s' "$3" > "$D/jp$n.txt"
  # one drawtext per wrapped command line (ffmpeg 8 shows a box for '\n' inside one drawtext)
  vf=""
  i=0
  while IFS= read -r line; do
    printf '%s' "$line" > "$D/cmd${n}_$i.txt"
    vf="${vf}drawtext=fontfile=$MONO:textfile=$D/cmd${n}_$i.txt:fontsize=17:fontcolor=0x9ad0ff:box=1:boxcolor=black@0.5:boxborderw=6:x=14:y=$((14 + i * 24)),"
    i=$((i + 1))
  done < "$D/cmd$n.txt"
  ffmpeg -y -v error -i "$D/s$n.mp4" -vf "${vf}\
drawtext=fontfile=$CJK:textfile=$D/en$n.txt:fontsize=36:fontcolor=white:box=1:boxcolor=black@0.45:boxborderw=14:x=(w-text_w)/2:y=h-text_h-86,\
drawtext=fontfile=$CJK:textfile=$D/jp$n.txt:fontsize=26:fontcolor=0xdddddd:box=1:boxcolor=black@0.45:boxborderw=10:x=(w-text_w)/2:y=h-text_h-36" \
    -c:v libx264 -pix_fmt yuv420p -crf 20 "$D/c$n.mp4"
}
cap 1 "2.4 million atoms, open to first frame in about a second" "240 万原子の HIV カプシド（3J3Q）を約 1 秒で表示"
cap 2 "Shadows, ambient occlusion, outlines" "影・環境光遮蔽・輪郭線（GroEL/GroES, 1AON）"
cap 3 "Transparent surfaces and glowing ligands" "半透明の分子表面と発光するリガンド（ヘモグロビン, 4HHB）"
cap 4 "AlphaFold models by accession, colored by pLDDT" "UniProt のアクセッションで AlphaFold モデルを取得、pLDDT で着色（p53）"
cap 5 "Nucleic acids with base ladders" "核酸は塩基の板付きで（B-DNA, 1BNA）"
cap 6 "Small molecules straight from PubChem" "PubChem から低分子を直接取得（アスピリン）"

# end card
printf '%s' "zigmol" > "$D/end1.txt"
printf '%s' "A light, fast molecular viewer in Zig. GUI, commands, and an MCP server for AI agents." > "$D/end2.txt"
printf '%s' "Zig 製の軽量・高速な分子ビューア。GUI もコマンドも、AI エージェント向けの MCP も同じコマンド層で。" > "$D/end3.txt"
printf '%s' "github.com/iwahibari/zigmol" > "$D/end4.txt"
ffmpeg -y -v error -f lavfi -i "color=c=0x0f141a:s=$SZ:d=5:r=$FPS" -vf "\
drawtext=fontfile=$CJK:textfile=$D/end1.txt:fontsize=96:fontcolor=white:x=(w-text_w)/2:y=200,\
drawtext=fontfile=$CJK:textfile=$D/end2.txt:fontsize=28:fontcolor=white:x=(w-text_w)/2:y=340,\
drawtext=fontfile=$CJK:textfile=$D/end3.txt:fontsize=24:fontcolor=0xdddddd:x=(w-text_w)/2:y=390,\
drawtext=fontfile=$MONO:textfile=$D/end4.txt:fontsize=30:fontcolor=0x9ad0ff:x=(w-text_w)/2:y=480" \
  -c:v libx264 -pix_fmt yuv420p -crf 20 "$D/c7.mp4"

printf "file 'c1.mp4'\nfile 'c2.mp4'\nfile 'c3.mp4'\nfile 'c4.mp4'\nfile 'c5.mp4'\nfile 'c6.mp4'\nfile 'c7.mp4'\n" > "$D/list.txt"
ffmpeg -y -v error -f concat -safe 0 -i "$D/list.txt" -c copy "$D/zigmol_showreel.mp4"
echo "wrote $D/zigmol_showreel.mp4"
