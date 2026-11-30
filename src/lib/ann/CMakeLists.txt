add_library(ann STATIC ann_numeric.c ann_vector.c)
target_link_libraries(ann m)

if(BUILD_TESTING)
    add_library(ann_test_backends STATIC ann_registry.c ann_flat.c)
    target_link_libraries(ann_test_backends ann)
endif()
