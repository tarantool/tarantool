include(CheckIncludeFileCXX)

set(usearch_dir "${PROJECT_SOURCE_DIR}/third_party/USearch")
add_library(USearch::USearch INTERFACE IMPORTED)
target_include_directories(USearch::USearch INTERFACE
    "${usearch_dir}/include" "${usearch_dir}/c")
target_compile_features(USearch::USearch INTERFACE cxx_std_20)
# GCC 9 requires an explicit flag for concepts even in C++20 mode.
if(CMAKE_CXX_COMPILER_ID STREQUAL "GNU" AND
   CMAKE_CXX_COMPILER_VERSION VERSION_LESS 10)
    target_compile_options(USearch::USearch INTERFACE -fconcepts)
endif()

function(usearch_check_header)
    # Override Tarantool's -std=c++17 for this header check.
    set(CMAKE_CXX_STANDARD 20)
    set(CMAKE_CXX_STANDARD_REQUIRED ON)
    set(CMAKE_REQUIRED_LIBRARIES USearch::USearch)
    check_include_file_cxx(usearch/basic/ram_index.hpp
                           HAVE_USEARCH_RAM_INDEX)
    if(NOT HAVE_USEARCH_RAM_INDEX)
        message(FATAL_ERROR
            "USearch requires a compiler that can build "
            "ram_index.hpp in C++20 mode.")
    endif()
endfunction()
usearch_check_header()

install(FILES "${usearch_dir}/LICENSE"
        DESTINATION ${CMAKE_INSTALL_DATADIR}/tarantool/licenses RENAME USearch)
