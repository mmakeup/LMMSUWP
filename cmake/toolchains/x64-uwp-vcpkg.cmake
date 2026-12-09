# Toolchain for building LMMS as a Universal Windows Platform (UWP) app for
# x64 (e.g. Xbox Series X|S in Dev Mode) with MSVC and vcpkg.
#
# Usage (from a "x64 uwp" MSVC developer environment, i.e. vcvarsall.bat x64 uwp):
#   cmake -S . -B build -G Ninja \
#     --toolchain <vcpkg>/scripts/buildsystems/vcpkg.cmake \
#     -DVCPKG_CHAINLOAD_TOOLCHAIN_FILE=<lmms>/cmake/toolchains/x64-uwp-vcpkg.cmake \
#     -DVCPKG_TARGET_TRIPLET=x64-uwp -DVCPKG_HOST_TRIPLET=x64-windows \
#     -DCMAKE_PREFIX_PATH=<Qt 5.15 UWP x64 kit>
#
# It can also be passed directly as -DCMAKE_TOOLCHAIN_FILE when dependencies
# are provided without vcpkg.

set(CMAKE_SYSTEM_NAME      WindowsStore)
set(CMAKE_SYSTEM_VERSION   10.0)
set(CMAKE_SYSTEM_PROCESSOR AMD64)
