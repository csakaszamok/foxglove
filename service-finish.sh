#!/bin/sh
# s6 runs this each time one of the programs in services/ has ended, in that program's folder and before it starts it
# again: finish <exit code, or 256 when a signal ended it> <signal>. It logs why, and makes a program that keeps ending
# at once wait longer before each new try (s6 itself leaves 1 s from start to start).
name=${PWD##*/}
how="exit code $1"
[ "$1" = 256 ] && how="signal $2"
# ../../stopping: service-stop.sh ends them all
if [ -e ../../stopping ]; then
    echo "foxglove: stopped: $name ($how)"
    exit 0
fi
read -r now _ < /proc/uptime
read -r started 2>/dev/null < started || started=0
read -r quick 2>/dev/null < quick || quick=0
# frpc ends whenever frps does not answer, and may take 10 s and more to find that out. While frps is away its pause
# grows further than the others', or a day of that would fill the log; it is back within those 30 s once frps is
good=5 max=5
[ "$name" = frpc ] && good=30 max=30
if [ $((${now%.*} - started)) -lt "$good" ]; then quick=$((quick + 1)); else quick=0; fi
echo "$quick" > quick
pause=$((quick > 1 ? quick - 1 : 0))
[ "$pause" -gt "$max" ] && pause=$max
echo "foxglove: $name ended ($how), starting it again"
while [ "$pause" -gt 0 ] && [ ! -e ../../stopping ]; do sleep 1; pause=$((pause - 1)); done
exit 0
