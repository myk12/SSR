#!/bin/bash
# run.sh MODEL [TLC options]: TLC on MODEL.tla with MODEL.cfg (JDK and tla2tools.jar in $TLA_HOME, default ~/opt/tla)
cd "$(dirname "$0")"
M=$1; shift
exec ${TLA_HOME:-$HOME/opt/tla}/jdk/bin/java -XX:+UseParallelGC -Xmx${TLC_HEAP:-16g} -cp ${TLA_HOME:-$HOME/opt/tla}/tla2tools.jar tlc2.TLC \
     -workers ${TLC_WORKERS:-16} -noGenerateSpecTE -metadir ${TLC_META:-/tmp/$USER-tlc}/$M -config ${CFG:-$M.cfg} "$@" $M.tla
