#!/bin/zsh
# Render a jamjamjam export without modifying the WAV or replacing an existing movie.
set -eu
set -o pipefail
export LC_ALL=C
if (( $# < 1 || $# > 2 )); then
  print -u2 'Usage: ./visualize.sh track.wav [output.mp4]'
  exit 2
fi
root=${0:A:h}
studio=${BLOODSHOT_ROOT:-$HOME/code/bloodshot}
studio=${studio:A}
input=${1:a}
output=${2:-${input:r}.mp4}
output=${output:a}
die() { print -u2 -- "$1"; exit 1; }
[[ -f $input && -r $input && ${input:e:l} == wav ]] || die "Expected a readable WAV: $input"
[[ ${output:e:l} == mp4 && -d ${output:h} ]] || die "Expected an MP4 path in an existing folder: $output"
[[ ! -e $output && ! -L $output ]] || die "Already exists: $output (choose another output path)"
[[ -x $studio/scripts/bloodshot ]] || die "Set BLOODSHOT_ROOT to your Bloodshot checkout."
for cmd in ffmpeg ffprobe; do
  command -v $cmd >/dev/null || die "Missing $cmd. Install FFmpeg first."
done
channels=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of csv=p=0 "$input")
audio_opts=()
case $channels in
  1) audio_opts=(-af 'pan=stereo|c0=c0|c1=c0') ;;
  2) ;;
  *) die 'Use a mono or stereo WAV.' ;;
esac
export JAM_FONT="$root/fonts/DepartureMono-Regular.otf"
export JAM_WAV="$input"
day_pattern='[0-9]{4}-[0-9]{2}-[0-9]{2}'
if [[ ${input:t:r} =~ $day_pattern ]]; then
  day=$MATCH
  [[ $(date -j -f %Y-%m-%d "$day" +%F) == $day ]] || die "Invalid date: $day"
  export JAM_DATE=$(date -j -f %Y-%m-%d "$day" '+%a  %b %d  %Y' | tr '[:lower:]' '[:upper:]')
else
  export JAM_DATE=$(date -r "$input" '+%a  %b %d  %Y' | tr '[:lower:]' '[:upper:]')
fi
cd "$studio"
film=src/examples/flagship/jamday.blood
template="$root/assets/jamday.blood.in"
# Keep the compiled film usable for stills and subsequent renders.
if [[ ! -e $film ]]; then cp -n "$template" "$film"; fi
cmp -s "$template" "$film" || die "Different film already exists at $studio/$film. Reconcile it with $template first."
tmp=$(mktemp -d "${output:h}/.jamday.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
./scripts/bloodshot render jamday "$tmp/picture.mp4" --preset social-x --size 1080x1080 --fps 30 --shutter-samples 1 --no-audio
ffmpeg -nostdin -v error -n -i "$tmp/picture.mp4" -i "$input" -map 0:v:0 -map 1:a:0 \
  -c:v copy "${audio_opts[@]}" -c:a aac -b:a 256k -movflags +faststart "$tmp/final.mp4"
mv -n "$tmp/final.mp4" "$output"
[[ ! -e $tmp/final.mp4 ]] || die "Could not save $output"
print -r -- "$output"
