#!/usr/bin/env bash
# Fetch a DWD ICON-EU cycle from the DWD open-data server, regrid it to the
# 0.0625° regular lat-lon grid and concatenate it into a single GRIB2.
#
# Since early December 2026 DWD only publishes ICON-EU on its native
# triangular grid (GRIB2 grid template 101, 768 608 cells), under
#   /weather/nwp/v1/m/icon-eu/p/<PARAM>/r/<YYYY-MM-DDTHH:00>/s/PT<HHH>H00M.grib2
# one uncompressed file per parameter per forecast step (~1 MB each). The
# old bzip2'd regular lat-lon tree (/weather/nwp/icon-eu/grib/) is gone.
# wgrib2 cannot read that grid, so CDO remaps it (4-neighbour inverse
# distance weighting) onto the regular grid DWD used to ship: 29.5–70.5°N,
# 23.5°W–62.5°E, 0.0625°. Native winds are already earth-relative.
# We keep hourly steps to +78 h, then 3-hourly to +120 h, for the
# 00/06/12/18Z runs (03/09/15/21Z stop at +51 h and are not used).
# Usage: fetch_iconeu.sh <YYYY-MM-DD> <HH> <out.grib2>
set -euo pipefail
DATE="${1:?date}"; HOUR="${2:?hour}"; OUT="${3:?out}"
RUN="${DATE//-/}${HOUR}"
BASE="https://opendata.dwd.de/weather/nwp/v1/m/icon-eu/p"
RUNDIR="${DATE}T${HOUR}%3A00"
PARAMS=(U_10M V_10M VMAX_10M PMSL T_2M)
STEPS=($(seq -f '%03g' 0 78) $(seq -f '%03g' 81 3 120))

TMP="${OUT}.d"
rm -rf "$TMP"; mkdir -p "$TMP"

# Cell-centre coordinates of the native grid (CLON/CLAT, time-invariant).
# DWD keeps them only under the newest run directory, so take that one.
latest=$(curl -fsS --retry 3 --retry-all-errors --max-time 30 "$BASE/CLAT/r/" \
  | grep -o 'href="[0-9][^"]*/"' | tail -1 | cut -d'"' -f2)
[ -n "$latest" ] || { echo "no CLAT run listed for ICON-EU" >&2; exit 1; }
for c in CLON CLAT; do
  curl -fsS --retry 6 --retry-delay 5 --retry-all-errors --connect-timeout 20 \
    --max-time 120 -o "$TMP/$c.grib2" "$BASE/$c/r/${latest}s/PT000H00M.grib2"
done

# 465 small files: 4 at a time. The server sometimes resets connections,
# hence --retry-all-errors. A file that still fails leaves no output and
# the completeness check below aborts the build.
list="$TMP/urls.txt"
: > "$list"
for p in "${PARAMS[@]}"; do
  for s in "${STEPS[@]}"; do
    printf '%s %s\n' "$BASE/$p/r/$RUNDIR/s/PT${s}H00M.grib2" "$TMP/${s}_${p}.grib2" >> "$list"
  done
done
xargs -P 4 -L 1 bash -c '
  curl -fsS --retry 6 --retry-delay 5 --retry-all-errors --connect-timeout 20 \
       --max-time 120 -o "$1.part" "$0" && mv "$1.part" "$1" \
    || echo "failed to fetch $(basename "$0")" >&2
' < "$list"

ICON="$TMP/icon_native.grib2"
: > "$ICON"
for s in "${STEPS[@]}"; do
  for p in "${PARAMS[@]}"; do
    f="$TMP/${s}_${p}.grib2"
    [ -s "$f" ] || { echo "missing ${p} +${s}h for ICON-EU ${RUN}" >&2; exit 1; }
    cat "$f" >> "$ICON"
  done
done

# Grid descriptions for CDO: the native cells as an unstructured grid built
# from CLON/CLAT, and the target regular grid.
wgrib2 "$TMP/CLON.grib2" -no_header -text "$TMP/clon.txt" >/dev/null
wgrib2 "$TMP/CLAT.grib2" -no_header -text "$TMP/clat.txt" >/dev/null
n=$(wc -l < "$TMP/clon.txt")
{ echo "gridtype = unstructured"; echo "gridsize = $n"
  echo "xvals ="; cat "$TMP/clon.txt"; echo "yvals ="; cat "$TMP/clat.txt"; } > "$TMP/icon.griddes"
cat > "$TMP/target.griddes" <<'G'
gridtype = lonlat
xsize    = 1377
ysize    = 657
xfirst   = -23.5
xinc     = 0.0625
yfirst   = 29.5
yinc     = 0.0625
G
cdo -s gendis,"$TMP/target.griddes" -setgrid,"$TMP/icon.griddes" "$TMP/000_T_2M.grib2" "$TMP/weights.nc"
# ecCodes prints a harmless "section2Padding" error per message on write.
cdo -s -f grb2 remap,"$TMP/target.griddes","$TMP/weights.nc" \
  -setgrid,"$TMP/icon.griddes" "$ICON" "$OUT" 2> >(grep -v section2Padding >&2)
n_out=$(wgrib2 "$OUT" | wc -l)
[ "$n_out" -eq $(( ${#PARAMS[@]} * ${#STEPS[@]} )) ] \
  || { echo "regrid wrote $n_out messages for ICON-EU ${RUN}" >&2; exit 1; }

# Significant wave height from DWD's EWAM (European wave model, 0.05° x
# 0.1°, 30–66°N 10.5°W–42°E, driven by ICON-EU). EWAM only runs at 00Z and
# 12Z, hourly to +78 h: use the run at or just before this ICON-EU cycle
# (messages carry their own reference time, so valid times stay right).
# Best effort: waves are a bonus, a missing file must not fail the build.
EH=$(( 10#$HOUR / 12 * 12 )); EH=$(printf '%02d' "$EH")
ERUN="${DATE//-/}${EH}"
EBASE="https://opendata.dwd.de/weather/maritime/wave_models/ewam/grib/${EH}/swh"
: > "$list"
for s in $(seq -f '%03g' 0 78); do
  printf '%s %s\n' "$EBASE/EWAM_SWH_${ERUN}_${s}.grib2.bz2" "$TMP/ewam_${s}.grib2.bz2" >> "$list"
done
xargs -P 4 -L 1 bash -c '
  curl -fsS --retry 3 --retry-delay 5 --retry-all-errors --connect-timeout 20 \
       --max-time 120 -o "$1.part" "$0" 2>/dev/null && mv "$1.part" "$1" || true
' < "$list"
n_wave=0
for f in "$TMP"/ewam_*.grib2.bz2; do
  [ -s "$f" ] || continue
  bunzip2 -c "$f" >> "$OUT" && n_wave=$((n_wave+1))
done
echo "EWAM ${ERUN}: $n_wave/79 wave-height steps"

rm -rf "$TMP"
echo "ICON-EU cycle bundled into $OUT ($(stat -c%s "$OUT") bytes)"
