add_library(ann STATIC ann_numeric.c ann_flat.c ann_vector.c)
target_link_libraries(ann m)

add_library(ann_backends STATIC ann_registry.c)
target_link_libraries(ann_backends ann)
