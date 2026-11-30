add_library(ann STATIC ann_numeric.c)
target_link_libraries(ann m)

add_library(ann_test_backends STATIC ann_registry.c ann_flat.c)
target_link_libraries(ann_test_backends ann)
