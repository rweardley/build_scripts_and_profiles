#!/bin/bash

# manually checkout Cardinal before running this build script
#     --> git clone https://github.com/neams-th-coe/cardinal.git
# and remember to also
#     1. add CARDINAL_HOME to your $PATH
#     --> export CARDINAL_HOME=$HOME/software/cardinal_v26_build/cardinal/
#     --> export PATH=$CARDINAL_HOME:$PATH
#     2. set the NEKRS_HOME environment variable
#     --> export NEKRS_HOME=$HOME/software/cardinal_v26_build/cardinal/install

set -eo pipefail

# =============================================================================
# Build controls
# =============================================================================
# METHOD: opt or dbg
# REBUILD_MODE: none, nekrs, or deps
#   none  - build Cardinal without forcing a dependency rebuild
#   nekrs - rebuild NekRS only
#   deps  - clean and rebuild all dependencies, including NekRS
export METHOD=opt
export METHODS="$METHOD"

REBUILD_MODE=deps

export MOOSE_JOBS=32

# GPU backend used by Cardinal/NekRS.
CUDA=false
HIP=true
OPENCL=false

# Optional Cardinal dependencies.
export ENABLE_NEK=true
export ENABLE_OPENMC=false
export ENABLE_DAGMC=false


# =============================================================================
# Zenith build environment
# =============================================================================
module purge
module load rhel9/mi355x/base
module load rocm/7.14
module load openmpi/5.0.10/
module load hdf5/1.14.6/llvm-amdgpu-7.14/openmpi/eoscda75
module load python/3.14.6/

export AMDGPU_TARGETS=gfx950 GPU_TARGETS=gfx950 HIP_PLATFORM=amd
export CC=mpicc CXX=mpicxx FC=mpif90

# Python environment used by the Cardinal build.
source setup-cardinal-venv.sh

# Run this script from the directory containing the Cardinal checkout.
INSTALL_DIR="${PWD}"
export CARDINAL_DIR="${INSTALL_DIR}/cardinal"

# Reject invalid rebuild modes before modifying the build tree.
case "$REBUILD_MODE" in
    none|nekrs|deps) ;;
    *)
        echo "Invalid REBUILD_MODE: $REBUILD_MODE"
        echo "Use one of: none, nekrs, deps"
        exit 1
        ;;
esac

cd "$CARDINAL_DIR"
echo "$PWD"


# =============================================================================
# Full dependency rebuild
# =============================================================================
if [[ "$REBUILD_MODE" == "deps" ]] ; then
    echo "=== Cleaning previous build products ==="

    # Preserve source trees while removing generated build/install products.
    rm -rf "$CARDINAL_DIR/build"
    rm -rf "$CARDINAL_DIR/install"
    rm -rf "$CARDINAL_DIR/contrib/moose/petsc/arch-moose"
    rm -rf "$CARDINAL_DIR/contrib/moose/libmesh/build"
    rm -rf "$CARDINAL_DIR/contrib/moose/libmesh/installed"
    rm -rf "$CARDINAL_DIR/contrib/moose/framework/contrib/wasp/install"
    rm -rf "$CARDINAL_DIR/libtirpc-1.3.7"
    rm -f  "$CARDINAL_DIR/libtirpc-1.3.7.tar.bz2"

    echo "=== Fetching Cardinal dependencies ==="
    ./scripts/get-dependencies.sh

    # NekRS bundles HYPRE 2.32, whose HIP code uses warp-sync builtins that
    # conflict with the ROCm 7 toolchain on Zenith. Disable those builtins.
    sed -i \
      's|set(HYPRE_DEVICE_COMPILER_FLAGS ${HYPRE_FLAGS_EXTRA})|set(HYPRE_DEVICE_COMPILER_FLAGS "${HYPRE_FLAGS_EXTRA} -DHIP_DISABLE_WARP_SYNC_BUILTINS")|' \
      contrib/nekRS/cmake/hypre.cmake

    # NekRS's bundled HYPRE does not automatically select the MI355X GPU target,
    # so explicitly configure HIP compilation for gfx950.
    sed -i \
      's|set(HYPRE_BACKEND "--with-hip")|set(HYPRE_BACKEND "--with-hip" "--with-gpu-arch=gfx950")|' \
      contrib/nekRS/cmake/hypre.cmake

    # Confirm the Zenith HYPRE patches were applied.
    grep -n 'HIP_DISABLE_WARP_SYNC_BUILTINS' contrib/nekRS/cmake/hypre.cmake
    grep -n -- '--with-gpu-arch=gfx950' contrib/nekRS/cmake/hypre.cmake

    # Ensure NekRS/HYPRE is configured again after patching.
    rm -rf build/nekrs

    # PETSc also downloads CMake, which is used for the remaining build.
    HYPRE_ARGS='--with-hip CUFLAGS="-x hip -std=c++17 -fPIC -g -O3 -fopenmp"'

    ./contrib/moose/scripts/update_and_rebuild_petsc.sh \
        --with-hip=1 \
        --with-hip-arch=gfx950 \
        --with-hipc=hipcc \
        --download-kokkos-cmake-arguments="-DGPU_TARGETS=gfx950" \
        --download-kokkos-kernels-cmake-arguments="-DGPU_TARGETS=gfx950" \
        --download-hypre=1 \
        --download-hypre-configure-arguments="$HYPRE_ARGS" \
        --download-libceed \
        --download-libceed-commit=fd85cfe \
        --download-superlu_dist-commit=178598c \
        --download-hypre-commit=e0ce798 \
        --download-cmake
fi


# =============================================================================
# PETSc CMake and libtirpc environment
# =============================================================================
# Prefer the CMake downloaded by PETSc over the system CMake.
export PATH="$CARDINAL_DIR/contrib/moose/petsc/arch-moose/bin:$PATH"
which cmake
cmake --version

if [[ "$REBUILD_MODE" == "deps" ]] ; then
    echo "=== Building libtirpc ==="

    RPC_URL="https://sourceforge.net/projects/libtirpc/files/libtirpc/"
    RPC_URL+="1.3.7/libtirpc-1.3.7.tar.bz2/download"

    wget "$RPC_URL" -O libtirpc-1.3.7.tar.bz2
    tar xjf libtirpc-1.3.7.tar.bz2

    cd libtirpc-1.3.7
    ./configure --prefix="$(pwd)" --disable-gssapi
    make -j"$MOOSE_JOBS" install
    cd ..
fi

# Make the local libtirpc available to libMesh and Cardinal.
export TIRPC_DIR="$CARDINAL_DIR/libtirpc-1.3.7"
export LIBRARY_PATH="$TIRPC_DIR/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
export LD_LIBRARY_PATH="$TIRPC_DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LDFLAGS="-L$TIRPC_DIR/lib -Wl,-rpath,$TIRPC_DIR/lib ${LDFLAGS:-}"


# =============================================================================
# libMesh and WASP
# =============================================================================
if [[ "$REBUILD_MODE" == "deps" ]] ; then
    echo "=== Building libMesh and WASP ==="

    ./contrib/moose/scripts/update_and_rebuild_libmesh.sh \
        --with-xdr-libname=tirpc \
        --with-xdr-include="$TIRPC_DIR/include/tirpc" \
        --with-xdr-libdir="$TIRPC_DIR/lib" \
        --with-mpi

    ./contrib/moose/scripts/update_and_rebuild_wasp.sh
fi


# =============================================================================
# NekRS rebuild and Zenith linker patch
# =============================================================================
if [[ "$REBUILD_MODE" == "nekrs" ]] ; then
    echo "=== Cleaning NekRS build directory ==="
    rm -rf "$CARDINAL_DIR/build/nekrs"
fi

if [[ "$REBUILD_MODE" == "nekrs" || "$REBUILD_MODE" == "deps" ]] ; then
    # Avoid a Nek5000/ScaLAPACK icopy_ symbol collision in the JIT library.
    # Alternative at run time: export LDFLAGS="-Wl,-Bsymbolic-functions ${LDFLAGS:-}"
    if grep -q 'set(LDFLAGS_ " -fuse-ld=bfd -Wl,--no-relax")' \
        contrib/nekRS/cmake/nek5000.cmake; then

        sed -i \
            's|set(LDFLAGS_ " -fuse-ld=bfd -Wl,--no-relax")|set(LDFLAGS_ "-Wl,-Bsymbolic-functions -fuse-ld=bfd -Wl,--no-relax")|' \
            contrib/nekRS/cmake/nek5000.cmake

    elif ! grep -q -- '-Wl,-Bsymbolic-functions' \
        contrib/nekRS/cmake/nek5000.cmake; then

        echo "ERROR: expected Nek5000 linker line not found"
        exit 1
    fi
fi


# =============================================================================
# OCCA backends
# =============================================================================
if $CUDA ; then
    sed -i s/"OCCA_CUDA_ENABLED=0"/"OCCA_CUDA_ENABLED=1"/g Makefile
fi

if $HIP ; then
    sed -i s/"OCCA_HIP_ENABLED=0"/"OCCA_HIP_ENABLED=1"/g Makefile
fi

if $OPENCL ; then
    sed -i s/"OCCA_OPENCL_ENABLED=0"/"OCCA_OPENCL_ENABLED=1"/g Makefile
fi


# =============================================================================
# Cardinal build
# =============================================================================
make -j"$MOOSE_JOBS" \
    MAKEFLAGS=-j"$MOOSE_JOBS" \
    METHOD="$METHOD" \
    BUILD_TYPE=Release \
    2>&1 | tee "build.${METHOD}.$(date +%Y%m%d-%Hh%Mm%Ss).log"
