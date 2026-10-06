# A macro to build the bundled libcurl
macro(curl_build)
    set(LIBCURL_SOURCE_DIR ${PROJECT_SOURCE_DIR}/third_party/curl)
    set(LIBCURL_BINARY_DIR ${PROJECT_BINARY_DIR}/build/curl/work)
    set(LIBCURL_INSTALL_DIR ${PROJECT_BINARY_DIR}/build/curl/dest)
    set(LIBCURL_CFLAGS ${DEPENDENCY_CFLAGS})

    get_filename_component(FOUND_ZLIB_ROOT_DIR ${ZLIB_INCLUDE_DIR} DIRECTORY)
    list(APPEND LIBCURL_CMAKE_FLAGS "-DZLIB_ROOT=${FOUND_ZLIB_ROOT_DIR}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_ZLIB=ON")

    # Check '-pthread' in openssl compile options.
    execute_process(COMMAND openssl version -f
                    OUTPUT_VARIABLE OPENSSL_COMPILE_OPTIONS)
    # Add pthread library for openssl static library linking.
    if(NOT OPENSSL_COMPILE_OPTIONS MATCHES ".* -pthread .*")
        set(LIBCURL_CFLAGS "${LIBCURL_CFLAGS} -pthread")
    endif()

    # Add librt for clock_gettime function definition.
    if(${CMAKE_MAJOR_VERSION} VERSION_LESS "3")
        CHECK_LIBRARY_EXISTS (rt clock_gettime "" HAVE_LIBRT)
        if (HAVE_LIBRT)
            set(LIBCURL_CFLAGS "${LIBCURL_CFLAGS} -lrt")
        endif()
    endif()

    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_C_FLAGS=${LIBCURL_CFLAGS}")

    # Switch on the static build.
    #
    # The BUILD_STATIC_CURL option has no effect, because
    # BUILD_CURL_EXE iS OFF. It is set for consistency:
    # our approach is to set all options explicitly.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_STATIC_LIBS=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_STATIC_CURL=ON")

    # Switch off the shared build.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_SHARED_LIBS=OFF")

    # curl uses visibility hiding mode for its symbols by default and
    # Tarantool tests can't use it. To fix it symbols hiding disabled
    # for gcc and clang.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_HIDDEN_SYMBOLS=OFF")

    # Let's disable testing for curl to save build time.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_TESTING=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_BUILD_EVERYTHING=OFF")

    # Let's disable building documentation for curl to save build time.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DENABLE_CURL_MANUAL=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_MISC_DOCS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_LIBCURL_DOCS=OFF")

    # That's for curl maintainers.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CLANG_TIDY=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CODE_COVERAGE=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_LINT=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DEBUG_GLOBAL_MEM=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_GCC_ANALYZER=OFF")

    # Setup use of openssl, use the same OpenSSL library
    # for libcurl as is used for tarantool itself.
    get_filename_component(FOUND_OPENSSL_ROOT_DIR ${OPENSSL_INCLUDE_DIR} DIRECTORY)
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_OPENSSL=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DOPENSSL_ROOT_DIR=${FOUND_OPENSSL_ROOT_DIR}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_MODULE_PATH=${PROJECT_SOURCE_DIR}/cmake")

    set(LIBCURL_FIND_ROOT_PATH "")

    # libcurl supports several DNS resolving mechanisms.
    #
    # | c-ares | th. res. | outcome                                        |
    # | ------ | -------- | ---------------------------------------------- |
    # | OFF    | OFF      | blocking DNS resolver (getaddrinfo)            |
    # | OFF    | ON       | mostly non-blocking via th. res.               |
    # | ON     | OFF      | non-blocking via c-ares                        |
    # | ON     | ON       | c-ares for HTTPS RR, th. res. for the rest [1] |
    #
    # We prefer c-ares if possible (see [2]). The threaded resolver otherwise.
    #
    # [1]: https://github.com/curl/curl/pull/16054
    # [2]: https://github.com/tarantool/tarantool/issues/4591
    if(BUNDLED_LIBCURL_USE_ARES)
        set(ENABLE_ARES "ON")
        set(ENABLE_THREADED_RESOLVER "OFF")
        list(APPEND LIBCURL_FIND_ROOT_PATH ${ARES_INSTALL_DIR})

        # nix's patched cmake breaks the `-DCMAKE_FIND_ROOT_PATH=<...>` way to
        # pass the library. `-D<libname>_INCLUDE_DIR=<...>` plus
        # `-D<libname>_LIBRARY=<...>` works. See gh-13862 for details.
        if(NOT "/" IN_LIST CMAKE_SYSTEM_PREFIX_PATH)
            list(APPEND LIBCURL_CMAKE_FLAGS
                "-DCARES_INCLUDE_DIR=${ARES_INSTALL_DIR}/include")
            list(APPEND LIBCURL_CMAKE_FLAGS
                "-DCARES_LIBRARY=${ARES_INSTALL_DIR}/lib/libcares.a")
        endif()
    else()
        set(ENABLE_ARES "OFF")
        set(ENABLE_THREADED_RESOLVER "ON")
    endif()
    list(APPEND LIBCURL_CMAKE_FLAGS "-DENABLE_ARES=${ENABLE_ARES}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DENABLE_THREADED_RESOLVER=${ENABLE_THREADED_RESOLVER}")
    unset(ENABLE_ARES)
    unset(ENABLE_THREADED_RESOLVER)

    # Setup http2 and nghttp2 library path
    if(BUNDLED_LIBCURL_USE_NGHTTP2)
        set(USE_NGHTTP2 "ON")
        list(APPEND LIBCURL_FIND_ROOT_PATH ${NGHTTP2_INSTALL_DIR})

        # Same as for c-ares above.
        if(NOT "/" IN_LIST CMAKE_SYSTEM_PREFIX_PATH)
            list(APPEND LIBCURL_CMAKE_FLAGS
                "-DNGHTTP2_INCLUDE_DIR=${NGHTTP2_INSTALL_DIR}/include")
            list(APPEND LIBCURL_CMAKE_FLAGS
                "-DNGHTTP2_LIBRARY=${NGHTTP2_INSTALL_DIR}/lib/libnghttp2.a")
        endif()
    else()
        set(USE_NGHTTP2 "OFF")
    endif()
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_NGHTTP2=${USE_NGHTTP2}")

    string(REPLACE ";" "$<SEMICOLON>" LIBCURL_FIND_ROOT_PATH_STR "${LIBCURL_FIND_ROOT_PATH}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_FIND_ROOT_PATH=${LIBCURL_FIND_ROOT_PATH_STR}")

    # Look for c-ares and nghttp2 at the paths above, not at the ones given
    # by pkg-config, which describes the packages installed on the host.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_PKGCONFIG=OFF")

    # On cmake CURL_USE_LIBSSH2 flag is enabled by default, we need to switch it
    # off to avoid of issues, like:
    #   ld: libssh2.c:(.text+0x4d8): undefined reference to `libssh2_*...
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_LIBSSH2=OFF")

    # Enable basic and digest auth methods, disable all the others.
    #
    # The built-in http client uses the libcurl's basic auth functionality, when
    # proxy or target URI is in the https://user:pass@<...> form or when the
    # `proxy_user_pwd` Lua API option is provided.
    #
    # The external smtp module may use the digest auth method.
    #
    # Enabling other auth methods would only add dead code, because the built-in
    # http client has no API to use them. Also, kerberos/negotiate require a new
    # GSSAPI dependency.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_BASIC_AUTH=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_BEARER_AUTH=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_DIGEST_AUTH=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_KERBEROS_AUTH=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_NEGOTIATE_AUTH=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_AWS=ON")

    # Don't attempt to find system CA bundle/certificates at
    # libcurl configuration step (build time). Fallback to
    # OpenSSL's SSL_CTX_set_default_verify_paths() instead and
    # configure the default paths in runtime (see
    # tnt_ssl_cert_paths_discover()).
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CA_BUNDLE=none")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CA_PATH=none")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CA_FALLBACK=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CA_NATIVE=OFF")
    # The curl tool isn't built, so no CA bundle is embedded into it.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_CA_EMBED=")

    # Even though we set the external project's install dir
    # below, we still need to pass the corresponding install
    # prefix via cmake arguments.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_INSTALL_PREFIX=${LIBCURL_INSTALL_DIR}")

    # The default values for the options below are not always
    # "./lib", "./bin"  and "./include", while curl expects them
    # to be.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_INSTALL_LIBDIR=lib")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_INSTALL_INCLUDEDIR=include")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_INSTALL_BINDIR=bin")

    # Pass the same toolchain as is used to build tarantool itself,
    # because they can be incompatible.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_C_COMPILER=${CMAKE_C_COMPILER}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_LINKER=${CMAKE_LINKER}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_AR=${CMAKE_AR}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_RANLIB=${CMAKE_RANLIB}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_NM=${CMAKE_NM}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_STRIP=${CMAKE_STRIP}")

    # Need to set values explicitly everything that is default, because
    # we don't know how defaults will be changed in a future and we don't
    # want to verify them each time we'll bump new libcurl version.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DPICKY_COMPILER=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_CURL_EXE=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_BROTLI=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_GNUTLS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_MBEDTLS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_WOLFSSL=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_RUSTLS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_GSASL=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_LIBIDN2=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_NGTCP2=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_QUICHE=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_PROXY_HTTP3=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_HTTP=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_PROXY=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_SHA512_256=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DENABLE_IPV6=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_COOKIES=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DBUILD_EXAMPLES=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_ECH=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_HTTPSRR=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DENABLE_UNIX_SOCKETS=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_FTP=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_FILE=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_LDAP=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_LDAPS=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_RTSP=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_DICT=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_TELNET=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_TFTP=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_POP3=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_IMAP=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_MQTT=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_GOPHER=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_IPFS=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_SMTP=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_ALTSVC=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_DOH=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_GETOPTIONS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_HSTS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_HTTP_AUTH=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_LIBCURL_OPTION=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_MIME=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_FORM_API=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_NETRC=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_ENABLE_NTLM=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_OPENSSL_AUTO_LOAD_CONFIG=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_PARSEDATE=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_PROGRESS_METER=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_SHUFFLE_DNS=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_SOCKETPAIR=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_VERBOSE_STRINGS=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_ENABLE_EXPORT_TARGET=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_ENABLE_SSL=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_LTO=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_GSSAPI=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_LIBSSH=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_LIBPSL=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_LIBUV=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_WERROR=OFF")
    # CURL_ZSTD adds zstd encoding/decoding support. Tuning libcurl's build to
    # catch the symbols may require extra work.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_ZSTD=OFF")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DLIBCURL_OUTPUT_NAME=libcurl")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DENABLE_DEBUG=${TARANTOOL_DEBUG}")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_WEBSOCKETS=ON")
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_UNITY_BUILD=OFF")
    # Note that CMake build does not allow build curl and libcurl debug
    # enabled, see https://github.com/curl/curl/blob/master/docs/INSTALL.cmake
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}")

    # We need PIC at least to enable build for Fedora on
    # ARM64 CPU. Without it configuration with Fedora
    # link hardening fails.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_POSITION_INDEPENDENT_CODE=ON")

    # For debug builds: name the library as libcurl.a, not
    # libcurl-d.a. We use this name below.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCMAKE_DEBUG_POSTFIX=")

    # Disables 'install' targets.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_INSTALL=OFF")

    # Disables local binding support.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_BINDLOCAL=OFF")

    # Disables headers-api support.
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_HEADERS_API=OFF")

    # The import/export sessions functionality is not provided by our
    # http.client.
    #
    # https://github.com/curl/curl/pull/15924
    list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_SSLS_EXPORT=OFF")

    # curl's internal option, added here with curl's default for completeness.
    #
    # https://github.com/curl/curl/pull/16278
    # https://github.com/curl/curl/pull/15841
    list(APPEND LIBCURL_CMAKE_FLAGS "-D_CURL_PREFILL=OFF")

    # When ON curl_easy_setopt()/curl_easy_getinfo() skips argument type
    # checking. Needed only to speed up building of testing targets.
    # Not recommended for a usual build.
    #
    # https://github.com/curl/curl/pull/19637
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_TYPECHECK=OFF")

    # When ON enables libbacktrace, a library to produce symbolic backtraces.
    #
    # For us it would require to add an extra dependency, so disabled.
    #
    # https://github.com/curl/curl/pull/19666
    # https://github.com/ianlancetaylor/libbacktrace
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_LIBBACKTRACE=OFF")

    # When ON enables options that aim to reduce executable size, but they
    # increase the static library size.
    #
    # Linux:
    # CFLAGS+=(-ffunction-sections -fdata-sections)
    # LDFLAGS+=-Wl,--gc-sections
    #
    # macOS:
    # LDFLAGS+=-Wl,-dead_strip
    #
    # The per-function sections are only profitable if we enable the
    # gc-sections linker flag *for our executable*.
    #
    # https://github.com/curl/curl/pull/20357
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DROP_UNUSED=OFF")

    # An alternative dependency detection method.
    #
    # https://github.com/curl/curl/pull/20814
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_USE_CMAKECONFIG=OFF")

    # RFC 9421 HTTP Message Signatures.
    #
    # Needs support in our http.client to actually be useful.
    #
    # https://github.com/curl/curl/pull/21239
    list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_DISABLE_HTTPSIG=ON")

    # macOS-specific features.
    if(APPLE)
        list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_APPLE_IDN=OFF")
        list(APPEND LIBCURL_CMAKE_FLAGS "-DUSE_APPLE_SECTRUST=OFF")
        list(APPEND LIBCURL_CMAKE_FLAGS "-DCURL_ENABLE_APPLE_FAST_UDP=OFF")
    endif()

    include(ExternalProject)
    ExternalProject_Add(
        bundled-libcurl-project
        SOURCE_DIR ${LIBCURL_SOURCE_DIR}
        PREFIX ${LIBCURL_INSTALL_DIR}
        DOWNLOAD_DIR ${LIBCURL_BINARY_DIR}
        TMP_DIR ${LIBCURL_BINARY_DIR}/tmp
        STAMP_DIR ${LIBCURL_BINARY_DIR}/stamp
        BINARY_DIR ${LIBCURL_BINARY_DIR}/curl
        CONFIGURE_COMMAND
            ${CMAKE_COMMAND} -B <BINARY_DIR> -S <SOURCE_DIR>
                -G ${CMAKE_GENERATOR} ${LIBCURL_CMAKE_FLAGS}
        BUILD_COMMAND cd <BINARY_DIR> && ${CMAKE_MAKE_PROGRAM}
        INSTALL_COMMAND cd <BINARY_DIR> && ${CMAKE_MAKE_PROGRAM} install
        CMAKE_GENERATOR ${CMAKE_GENERATOR}
        BUILD_BYPRODUCTS ${LIBCURL_INSTALL_DIR}/lib/libcurl.a)

    add_library(bundled-libcurl STATIC IMPORTED GLOBAL)
    set_target_properties(bundled-libcurl PROPERTIES IMPORTED_LOCATION
        ${LIBCURL_INSTALL_DIR}/lib/libcurl.a)
    if (ENABLE_BUNDLED_ZLIB)
        # Need to build zlib first
        add_dependencies(bundled-libcurl-project bundled-zlib)
    endif()
    if (ENABLE_BUNDLED_OPENSSL)
        # Need to build openssl first
        add_dependencies(bundled-libcurl-project bundled-openssl)
    endif()
    if (BUNDLED_LIBCURL_USE_ARES)
        # Need to build ares first
        add_dependencies(bundled-libcurl-project bundled-ares)
    endif()
    if (BUNDLED_LIBCURL_USE_NGHTTP2)
        # Need to build nghttp2 first
        add_dependencies(bundled-libcurl-project bundled-nghttp2)
    endif()
    add_dependencies(bundled-libcurl bundled-libcurl-project)

    # NB: Requires the listed packages (and their headers) to be installed on
    # the system. Also, requires the `tarantool` executable to be in `PATH`.
    include(OptionCheck)
    add_option_check(curl
        SOURCE_DIR ${LIBCURL_SOURCE_DIR}
        OPTIONS_FILE ${PROJECT_SOURCE_DIR}/cmake/BuildLibCURL.cmake
        FLAGS ${LIBCURL_CMAKE_FLAGS}
        INCLUDES GNUInstallDirs CPack
        PACKAGES OpenSSL ZLIB Perl Cares NGHTTP2
        MODULE_PATH ${LIBCURL_SOURCE_DIR}/CMake
        # curl's CMake script drops CURL_CA_BUNDLE and CURL_CA_PATH from the
        # cache, which breaks our diagnostics: they are based on parsing the
        # CMake cache.
        IGNORED CURL_CA_BUNDLE CURL_CA_PATH)

    # Setup CURL_INCLUDE_DIRS & CURL_LIBRARIES for global use.
    set(CURL_INCLUDE_DIRS ${LIBCURL_INSTALL_DIR}/include)
    set(CURL_LIBRARIES bundled-libcurl ${ZLIB_LIBRARIES})
    if (BUNDLED_LIBCURL_USE_ARES)
        set(CURL_LIBRARIES ${CURL_LIBRARIES} ${ARES_LIBRARIES})
        if (TARGET_OS_DARWIN)
            set(CURL_LIBRARIES ${CURL_LIBRARIES} resolv)
        endif()
    endif()
    if (BUNDLED_LIBCURL_USE_NGHTTP2)
        set(CURL_LIBRARIES ${CURL_LIBRARIES} ${NGHTTP2_LIBRARIES})
    endif()
    if (TARGET_OS_LINUX OR TARGET_OS_FREEBSD)
        set(CURL_LIBRARIES ${CURL_LIBRARIES} rt)
    endif()

    unset(FOUND_ZLIB_ROOT_DIR)
    unset(FOUND_OPENSSL_ROOT_DIR)
    unset(LIBCURL_CFLAGS)
    unset(LIBCURL_INSTALL_DIR)
    unset(LIBCURL_BINARY_DIR)
    unset(LIBCURL_SOURCE_DIR)
endmacro(curl_build)
