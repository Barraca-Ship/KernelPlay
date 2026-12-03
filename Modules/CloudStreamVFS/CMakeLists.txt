cmake_minimum_required(VERSION 3.16)
project(CloudStreamVFS LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

find_package(Threads REQUIRED)

add_library(cloud_stream_vfs STATIC
    src/CloudStreamVFS.cpp
    src/PlatformFileIO.cpp
)

target_include_directories(cloud_stream_vfs
    PUBLIC
        ${CMAKE_CURRENT_SOURCE_DIR}/include
    PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/src
)

target_link_libraries(cloud_stream_vfs
    PUBLIC
        Threads::Threads
)

if(MSVC)
    target_compile_options(cloud_stream_vfs PRIVATE /W4 /WX- /utf-8)
else()
    target_compile_options(cloud_stream_vfs PRIVATE -Wall -Wextra -Wpedantic)
endif()

include(CTest)
if(BUILD_TESTING)
    add_executable(csvfs_native_tests
        tests/csvfs_native_tests.cpp
        ../Cores/KernelCoreLibretro/src/LibretroVfsBridge.cpp
        ../../KernelPlay/Core/Bridges/SPSCAudioRingBuffer.c
    )
    target_include_directories(csvfs_native_tests
        PRIVATE
            ${CMAKE_CURRENT_SOURCE_DIR}/include
            ${CMAKE_CURRENT_SOURCE_DIR}/src
            ${CMAKE_CURRENT_SOURCE_DIR}/../CoreAdapters/Cpp
            ${CMAKE_CURRENT_SOURCE_DIR}/../Cores/KernelCoreLibretro/include
            ${CMAKE_CURRENT_SOURCE_DIR}/../../KernelPlay/Core/Bridges
    )
    target_link_libraries(csvfs_native_tests
        PRIVATE
            cloud_stream_vfs
    )
    if(MSVC)
        target_compile_options(csvfs_native_tests PRIVATE /W4 /WX- /utf-8)
    else()
        target_compile_options(csvfs_native_tests PRIVATE -Wall -Wextra -Wpedantic)
    endif()

    add_test(NAME CloudStreamVFSNativeTests COMMAND csvfs_native_tests)
endif()
