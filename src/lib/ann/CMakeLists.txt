add_library(ann STATIC ann_numeric.c ann_flat.c ann_vector.c)
target_link_libraries(ann m)

add_library(ann_usearch STATIC ann_usearch.cc)
# Override the project-wide -std=c++17 even if C++20 is the default.
set_target_properties(ann_usearch PROPERTIES CXX_STANDARD 20
                      CXX_STANDARD_REQUIRED ON)
target_link_libraries(ann_usearch PRIVATE USearch::USearch PUBLIC ann)

add_library(ann_backends STATIC ann_registry.c)
target_link_libraries(ann_backends ann_usearch ann)

if(BUILD_TESTING)
    add_library(ann_test_backends STATIC ann_registry.c)
    target_compile_definitions(ann_test_backends PRIVATE ENABLE_ANN_FLAT)
    target_link_libraries(ann_test_backends ann_usearch ann)
endif()
