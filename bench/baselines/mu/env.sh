# Mu's build and run environment, user-local (no system package is installed):
# conan 1.x in bench/build/mu/local/venv, its cache in local/conanhome, memcached and
# libmemcached unpacked from Debian 11 packages into local/root.
MU=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MB=$(realpath -m "$MU/../../build/mu")      # Mu's products: bench/build/mu (code here, nothing built here)
export CONAN_USER_HOME=$MB/local/conanhome
export PATH=$MB/local/venv/bin:$MB/local/root/usr/bin:$PATH
export CPATH=$MB/local/root/usr/include${CPATH:+:$CPATH}
export LIBRARY_PATH=$MB/local/root/usr/lib/x86_64-linux-gnu${LIBRARY_PATH:+:$LIBRARY_PATH}
export LD_LIBRARY_PATH=$MB/local/root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
export CMAKE_PREFIX_PATH=$MB/local/root/usr${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}
