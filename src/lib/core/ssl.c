/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ssl.h"

#include <assert.h>
#include <errno.h>
#include <limits.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/types.h>
#include <sys/uio.h>

#include "diag.h"
#include "iostream.h"
#include "say.h"
#include "sio.h"
#include "ssl_error.h"
#include "trivia/util.h"
#include "uri/uri.h"

/** SSL connection iostream methods. */
static const struct iostream_vtab ssl_iostream_vtab;

#if OPENSSL_VERSION_NUMBER >= 0x30000000L
#include <openssl/provider.h>
static OSSL_PROVIDER *legacy_provider = NULL;
static OSSL_PROVIDER *default_provider = NULL;
#endif

#if defined(EMBED_GOST_ENGINE)
extern void
ENGINE_load_gost(void);
#else
static inline void
ENGINE_load_gost(void) {}
#endif /* EMBED_GOST_ENGINE */

/** Used by Lua FFI. */
long
ssl_openssl_version_number(void)
{
	return OPENSSL_VERSION_NUMBER;
}

#if OPENSSL_VERSION_NUMBER >= 0x30000000L
/**
 * Create an alias for SSL_get_peer_certificate(), which got renamed to
 * SSL_get1_peer_certificate() in OpenSSL 3.0. We should export both symbols for
 * the sake of backward compatibility. ssl.h contains a likewise define, remove
 * it.
 */

#undef SSL_get_peer_certificate

X509 *
SSL_get_peer_certificate(const SSL *s)
{
	return SSL_get1_peer_certificate(s);
}
#endif

void
ssl_init(void)
{
	/* NB: GOST engine must be loaded before OpenSSL initialization. */
	ENGINE_load_gost();
#if OPENSSL_VERSION_NUMBER < 0x10100000L || defined(LIBRESSL_VERSION_NUMBER)
	OpenSSL_add_all_digests();
	OpenSSL_add_all_ciphers();
	ERR_load_crypto_strings();
#else
	OPENSSL_init_crypto(0, NULL);
	OPENSSL_init_ssl(0, NULL);
#endif
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
	/* Needed to enable legacy algorithms, such as MD4. */
	legacy_provider = OSSL_PROVIDER_load(NULL, "legacy");
	if (legacy_provider == NULL)
		say_error("cannot load the Legacy OpenSSL provider");
	default_provider = OSSL_PROVIDER_load(NULL, "default");
	if (default_provider == NULL)
		say_error("cannot load the Default OpenSSL provider");
#endif
}

void
ssl_free(void)
{
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
	if (legacy_provider != NULL)
		OSSL_PROVIDER_unload(legacy_provider);
	if (default_provider != NULL)
		OSSL_PROVIDER_unload(default_provider);
#endif
#ifdef OPENSSL_cleanup
	OPENSSL_cleanup();
#endif
}

void
ssl_cert_info_delete(struct ssl_cert_info *info)
{
	while (info != NULL) {
		struct ssl_cert_info *next = info->next;
		OPENSSL_free(info->issuer);
		OPENSSL_free(info->subject);
		OPENSSL_free(info->serial);
		OPENSSL_free(info);
		info = next;
	}
}

/** Return the first common name in UTF-8, or an empty string if absent. */
static char *
ssl_cert_common_name(const X509_NAME *name)
{
	/* OpenSSL 1.1.1 takes a non-const name for this lookup. */
	int index = X509_NAME_get_index_by_NID((X509_NAME *)name,
					       NID_commonName, -1);
	if (index < 0)
		return OPENSSL_strdup("");
	const X509_NAME_ENTRY *entry = X509_NAME_get_entry(name, index);
	unsigned char *text = NULL;
	int len = ASN1_STRING_to_UTF8(&text, X509_NAME_ENTRY_get_data(entry));
	if (len < 0)
		return NULL;
	/* Embedded NUL cannot be represented as a label. */
	char *result = NULL;
	if (len == 0)
		result = OPENSSL_strdup("");
	else if (memchr(text, 0, len) == NULL)
		result = OPENSSL_strndup((const char *)text, len);
	OPENSSL_free(text);
	return result;
}

/** Return the next line without its line ending or trailing whitespace. */
static const char *
ssl_pem_line(const char **pos, const char *end, size_t *len)
{
	const char *line = *pos;
	const char *p = line;
	while (p < end && *p != '\n')
		p++;
	*pos = p < end ? p + 1 : p;
	while (p > line && (p[-1] == '\r' || p[-1] == ' ' ||
			    p[-1] == '\t'))
		p--;
	*len = p - line;
	return line;
}

/** Recognize marker-like lines, including incomplete markers. */
static bool
ssl_pem_marker(const char *line, size_t len, const char *prefix)
{
	size_t n = strlen(prefix);
	return len >= n && memcmp(line, prefix, n) == 0;
}

/** Check the marker and return its label. */
static bool
ssl_pem_label(const char *line, size_t len, const char *prefix,
	      const char **label, size_t *label_len)
{
	size_t n = strlen(prefix);
	if (len <= n + 6 || line[n] != ' ' ||
	    memcmp(line + len - 5, "-----", 5) != 0)
		return false;
	*label = line + n + 1;
	*label_len = len - n - 6;
	/* A separator must be surrounded by printable label characters. */
	bool separator = true;
	for (size_t i = 0; i < *label_len; ++i) {
		char c = (*label)[i];
		bool sep = c == ' ' || c == '-';
		if (c < ' ' || c > '~' || (sep && separator))
			return false;
		separator = sep;
	}
	return !separator;
}

int
ssl_cert_info_parse(const char *data, size_t size, struct ssl_cert_info **out)
{
	struct ssl_cert_info *head = NULL;
	struct ssl_cert_info **tail = &head;
	const char *error = "Invalid PEM certificate bundle";
	ASN1_TIME *epoch = NULL;
	*out = NULL;
	ERR_clear_error();
	if (size > INT_MAX) {
		diag_set(IllegalParams, "SSL certificate is too large");
		return -1;
	}
	if (memchr(data, 0, size) != NULL)
		goto fail;
	epoch = ASN1_TIME_set(NULL, 0);
	if (epoch == NULL)
		goto fail;
	const char *pos = data;
	const char *end = data + size;
	while (pos < end) {
		const char *block = pos;
		size_t line_len;
		const char *line = ssl_pem_line(&pos, end, &line_len);
		if (ssl_pem_marker(line, line_len, "-----END"))
			goto fail;
		if (!ssl_pem_marker(line, line_len, "-----BEGIN"))
			continue;
		const char *label;
		size_t label_len;
		if (!ssl_pem_label(line, line_len, "-----BEGIN", &label,
				   &label_len))
			goto fail;
		bool closed = false;
		while (pos < end) {
			line = ssl_pem_line(&pos, end, &line_len);
			if (ssl_pem_marker(line, line_len, "-----BEGIN"))
				goto fail;
			if (!ssl_pem_marker(line, line_len, "-----END"))
				continue;
			const char *end_label;
			size_t end_label_len;
			if (!ssl_pem_label(line, line_len, "-----END",
					   &end_label, &end_label_len) ||
			    label_len != end_label_len ||
			    memcmp(label, end_label, label_len) != 0)
				goto fail;
			closed = true;
			break;
		}
		if (!closed)
			goto fail;
		BIO *bio = BIO_new_mem_buf(block, (int)(pos - block));
		if (bio == NULL)
			goto fail;
		char *name = NULL;
		char *header = NULL;
		unsigned char *der = NULL;
		long der_size = 0;
		int rc = PEM_read_bio(bio, &name, &header, &der, &der_size);
		BIO_free(bio);
		bool valid_label = rc == 1 && strlen(name) == label_len &&
				   memcmp(name, label, label_len) == 0;
		bool is_cert = valid_label &&
			(strcmp(name, PEM_STRING_X509) == 0 ||
			 strcmp(name, PEM_STRING_X509_OLD) == 0 ||
			 strcmp(name, PEM_STRING_X509_TRUSTED) == 0);
		const unsigned char *cursor = der;
		X509 *cert = NULL;
		if (is_cert && header[0] == 0) {
			if (strcmp(name, PEM_STRING_X509_TRUSTED) == 0)
				cert = d2i_X509_AUX(NULL, &cursor, der_size);
			else
				cert = d2i_X509(NULL, &cursor, der_size);
			if (cert != NULL && cursor != der + der_size) {
				X509_free(cert);
				cert = NULL;
			}
		}
		OPENSSL_free(name);
		OPENSSL_free(header);
		OPENSSL_free(der);
		if (!valid_label || (is_cert && cert == NULL))
			goto fail;
		if (!is_cert)
			continue;
		struct ssl_cert_info *info = OPENSSL_zalloc(sizeof(*info));
		if (info == NULL) {
			X509_free(cert);
			goto fail;
		}
		*tail = info;
		tail = &info->next;
		unsigned int digest_size;
		int days, seconds;
		const ASN1_TIME *not_after = X509_get0_notAfter(cert);
		int valid =
			ASN1_TIME_diff(&days, &seconds, epoch, not_after) == 1;
		if (valid)
			info->not_after = (int64_t)days * 86400 + seconds;
		info->issuer = ssl_cert_common_name(X509_get_issuer_name(cert));
		const X509_NAME *subject = X509_get_subject_name(cert);
		info->subject = ssl_cert_common_name(subject);
		ASN1_INTEGER *number = X509_get_serialNumber(cert);
		BIGNUM *serial = ASN1_INTEGER_to_BN(number, NULL);
		if (serial != NULL) {
			info->serial = BN_bn2hex(serial);
			if (info->serial != NULL) {
				char *digits = info->serial +
					(info->serial[0] == '-');
				char *first = digits;
				while (first[0] == '0' && first[1] != 0)
					first++;
				memmove(digits, first, strlen(first) + 1);
			}
		}
		BN_free(serial);
		valid = valid && info->issuer != NULL &&
			info->subject != NULL && info->serial != NULL &&
			X509_digest(cert, EVP_sha256(), info->fingerprint,
				    &digest_size) == 1 &&
			digest_size == sizeof(info->fingerprint);
		X509_free(cert);
		if (!valid)
			goto fail;
		for (struct ssl_cert_info *p = head; p != info; p = p->next) {
			if (memcmp(p->fingerprint, info->fingerprint,
				   digest_size) == 0) {
				error = "Duplicate certificate in PEM bundle";
				goto fail;
			}
		}
	}
	if (head == NULL)
		goto fail;
	ASN1_TIME_free(epoch);
	*out = head;
	return 0;
fail:
	ASN1_TIME_free(epoch);
	ssl_cert_info_delete(head);
	diag_set(SSLError, "%s", error);
	return -1;
}

/**
 * Dummy callback passed to SSL_CTX_set_default_passwd_cb.
 * Used to disable command-line prompt.
 */
static int
dummy_passwd_cb(char *buf, int size, int rwflag, void *u)
{
	/* Pass phrase protected keys are not supported yet. */
	(void)buf;
	(void)size;
	(void)rwflag;
	(void)u;
	return 0;
}

/**
 * Loads SSL private key and returns 0 on success or -1 with diag on error.
 *
 * The private key file may be encrypted. This function tries to decrypt
 * the key using passwords in the following order:
 *  1. String stored in the passwd argument. Skipped if passwd is NULL.
 *  2. Every line from the file specified by the passwd_file argument.
 *     Skipped if passwd_file is NULL.
 *  3. Empty password.
 */
static int
load_private_key(SSL_CTX *ssl_ctx, const char *key_file,
		 const char *passwd, const char *passwd_file)
{
	/*
	 * Set the password callback to NULL to make the SSL library use
	 * the callback userdata for a password.
	 */
	SSL_CTX_set_default_passwd_cb(ssl_ctx, NULL);

	if (passwd != NULL) {
		/*
		 * Try to load the key file using the password specified
		 * in the passwd argument.
		 */
		SSL_CTX_set_default_passwd_cb_userdata(ssl_ctx, (void *)passwd);
		int ret = SSL_CTX_use_PrivateKey_file(ssl_ctx, key_file,
						      SSL_FILETYPE_PEM);
		SSL_CTX_set_default_passwd_cb_userdata(ssl_ctx, NULL);
		if (ret == 1)
			return 0;
	}
	if (passwd_file != NULL) {
		/*
		 * Try to load the key file using every password stored in
		 * the password file.
		 */
		FILE *f = fopen(passwd_file, "r");
		if (f == NULL) {
			diag_set(SystemError,
				 "Error reading SSL password file '%s'",
				 passwd_file);
			return -1;
		}
		char *buf = NULL;
		size_t buf_size = 0;
		bool is_error = false;
		bool is_loaded = false;
		while (true) {
			/* Read a line from the password file. */
			errno = 0;
			ssize_t len = getline(&buf, &buf_size, f);
			if (len <= 0) {
				if (errno == 0)
					break; /* EOF */
				diag_set(SystemError,
					 "Error reading SSL password file '%s'",
					 passwd_file);
				is_error = true;
				break;
			}
			char *s = buf;
			/* Trim a terminating new line. */
			if (s[len - 1] == '\n')
				s[len - 1] = '\0';
			/* Try to load the key file using the password. */
			SSL_CTX_set_default_passwd_cb_userdata(ssl_ctx, s);
			int ret = SSL_CTX_use_PrivateKey_file(ssl_ctx, key_file,
							      SSL_FILETYPE_PEM);
			SSL_CTX_set_default_passwd_cb_userdata(ssl_ctx, NULL);
			if (ret == 1) {
				is_loaded = true;
				break;
			}
			/* Ignore the error and try another password. */
			ERR_clear_error();
		}
		free(buf);
		fclose(f);
		if (is_loaded)
			return 0;
		if (is_error)
			return -1;
	}
	/* Try to load the key file without a password. */
	SSL_CTX_set_default_passwd_cb(ssl_ctx, dummy_passwd_cb);
	int ret = SSL_CTX_use_PrivateKey_file(ssl_ctx, key_file,
					      SSL_FILETYPE_PEM);
	SSL_CTX_set_default_passwd_cb(ssl_ctx, NULL);
	if (ret != 1) {
		diag_set(SSLError, "Error loading SSL private key '%s'",
			 key_file);
		return -1;
	}
	return 0;
}

struct ssl_iostream_ctx *
ssl_iostream_ctx_new(enum iostream_mode mode, const struct uri *uri)
{
	const char *cert_file = uri_param(uri, "ssl_cert_file", 0);
	const char *key_file = uri_param(uri, "ssl_key_file", 0);
	const char *ca_file = uri_param(uri, "ssl_ca_file", 0);
	const char *ciphers = uri_param(uri, "ssl_ciphers", 0);
	const char *passwd = uri_param(uri, "ssl_password", 0);
	const char *passwd_file = uri_param(uri, "ssl_password_file", 0);
	if (mode == IOSTREAM_SERVER && cert_file == NULL) {
		diag_set(IllegalParams, "SSL certificate missing");
		goto err;
	}
	if (mode == IOSTREAM_SERVER && key_file == NULL) {
		diag_set(IllegalParams, "SSL private key missing");
		goto err;
	}
	const SSL_METHOD *method;
	if (mode == IOSTREAM_SERVER) {
		method = TLS_server_method();
	} else {
		assert(mode == IOSTREAM_CLIENT);
		method = TLS_client_method();
	}
	SSL_CTX *ssl_ctx = SSL_CTX_new(method);
	if (ssl_ctx == NULL) {
		diag_set(SSLError, "SSL_CTX_new");
		goto err;
	}
	/*
	 * Require TLSv1.2, because other protocol versions don't seem to
	 * support the GOST cipher:
	 *
	 *   $ openssl ciphers -s -tls1_2 | tr ':' '\n' | grep GOST
	 *
	 * (Should we add a configuration parameter for this?)
	 */
	if (SSL_CTX_set_min_proto_version(ssl_ctx, TLS1_2_VERSION) != 1 ||
	    SSL_CTX_set_max_proto_version(ssl_ctx, TLS1_2_VERSION) != 1) {
		diag_set(SSLError, "Error setting SSL protocol version");
		goto err_ctx;
	}
	if (cert_file != NULL &&
	    SSL_CTX_use_certificate_file(ssl_ctx, cert_file,
					 SSL_FILETYPE_PEM) != 1) {
		diag_set(SSLError, "Error loading SSL certificate '%s'",
			 cert_file);
		goto err_ctx;
	}
	if (key_file != NULL &&
	    load_private_key(ssl_ctx, key_file, passwd, passwd_file) != 0) {
		goto err_ctx;
	}
	if (ca_file != NULL &&
	    SSL_CTX_load_verify_locations(ssl_ctx, ca_file, NULL) != 1) {
		diag_set(SSLError, "Error loading SSL CA '%s'", ca_file);
		goto err_ctx;
	}
	if (ca_file != NULL) {
		SSL_CTX_set_verify(ssl_ctx, SSL_VERIFY_PEER |
				   SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
	}
	/*
	 * NB: SSL_CTX_set_cipher_list() only works for procol versions TLSv1.2
	 * and below. For TLSv1.3 we'd have to use SSL_CTX_set_ciphersuites()
	 * instead.
	 */
	if (ciphers != NULL &&
	    SSL_CTX_set_cipher_list(ssl_ctx, ciphers) != 1) {
		diag_set(SSLError, "Error setting SSL ciphers '%s'", ciphers);
		goto err_ctx;
	}
#ifdef SSL_OP_IGNORE_UNEXPECTED_EOF
	/* Supported since 3.0 */
	SSL_CTX_set_options(ssl_ctx, SSL_OP_IGNORE_UNEXPECTED_EOF);
#endif
	return (struct ssl_iostream_ctx *)ssl_ctx;
err_ctx:
	SSL_CTX_free(ssl_ctx);
err:
	return NULL;
}

struct ssl_iostream_ctx *
ssl_iostream_ctx_dup(struct ssl_iostream_ctx *ssl_ctx_arg)
{
	SSL_CTX *ssl_ctx = (SSL_CTX *)ssl_ctx_arg;
	/*
	 * We bump the SSL_CTX reference counter instead of copying it.
	 * It's okay because SSL_CTX isn't modified after construction.
	 */
	if (ssl_ctx != NULL && SSL_CTX_up_ref(ssl_ctx) != 1)
		panic("Unexpected SSL_CTX_up_ref error");
	return (struct ssl_iostream_ctx *)ssl_ctx;
}

void
ssl_iostream_ctx_delete(struct ssl_iostream_ctx *ssl_ctx_arg)
{
	SSL_CTX *ssl_ctx = (SSL_CTX *)ssl_ctx_arg;
	SSL_CTX_free(ssl_ctx);
}

int
ssl_iostream_create(struct iostream *io, int fd, enum iostream_mode mode,
		    const struct ssl_iostream_ctx *ssl_ctx_arg)
{
	iostream_clear(io);
	SSL_CTX *ssl_ctx = (SSL_CTX *)ssl_ctx_arg;
	SSL *ssl = SSL_new(ssl_ctx);
	if (ssl == NULL) {
		diag_set(SSLError, "SSL_new");
		return -1;
	}
	if (SSL_set_fd(ssl, fd) != 1) {
		diag_set(SSLError, "SSL_set_fd");
		SSL_free(ssl);
		return -1;
	}
	if (mode == IOSTREAM_SERVER) {
		SSL_set_accept_state(ssl);
	} else {
		assert(mode == IOSTREAM_CLIENT);
		SSL_set_connect_state(ssl);
	}
	assert(fd >= 0);
	io->fd = fd;
	io->flags = IOSTREAM_IS_ENCRYPTED;
	io->data = ssl;
	io->vtab = &ssl_iostream_vtab;
	return 0;
}

/** iostrem_vtab::destroy */
static void
ssl_iostream_destroy(struct iostream *io)
{
	SSL *ssl = io->data;
	SSL_free(ssl);
}

/** iostrem_vtab::read */
static ssize_t
ssl_iostream_read(struct iostream *io, void *buf, size_t count)
{
	SSL *ssl = io->data;
	errno = 0;
	size_t n_read;
	/* SSL_get_error() needs an empty error queue. */
	ERR_clear_error();
	int ret = SSL_read_ex(ssl, buf, count, &n_read);
	if (ret == 1)
		return n_read;
	int err = SSL_get_error(ssl, ret);
	switch (err) {
	case SSL_ERROR_ZERO_RETURN:
		return 0;
	case SSL_ERROR_WANT_READ:
		return IOSTREAM_WANT_READ;
	case SSL_ERROR_WANT_WRITE:
		return IOSTREAM_WANT_WRITE;
	case SSL_ERROR_SSL:
		diag_set(SSLError, "SSL_read(%zd), called on %s",
			 count, sio_socketname(io->fd));
		return IOSTREAM_ERROR;
	default:
		assert(err == SSL_ERROR_SYSCALL);
		if (errno == 0) {
			/*
			 * The remote end closed the socket for writing.
			 * The OpenSSL library treats this situation as
			 * a system error with errno = 0. We ignore it.
			 */
			return 0;
		}
		diag_set(SocketError, sio_socketname(io->fd),
			 "SSL_read(%zd)", count);
		return IOSTREAM_ERROR;
	}
}

/** iostrem_vtab::write */
static ssize_t
ssl_iostream_write(struct iostream *io, const void *buf, size_t count)
{
	SSL *ssl = io->data;
	size_t n_written;
	/* SSL_get_error() needs an empty error queue. */
	ERR_clear_error();
	int ret = SSL_write_ex(ssl, buf, count, &n_written);
	if (ret == 1)
		return n_written;
	int err = SSL_get_error(ssl, ret);
	switch (err) {
	case SSL_ERROR_WANT_READ:
		return IOSTREAM_WANT_READ;
	case SSL_ERROR_WANT_WRITE:
		return IOSTREAM_WANT_WRITE;
	/*
	 * With SSL_OP_IGNORE_UNEXPECTED_EOF option writing to peer
	 * that does not support SSL returns SSL_ERROR_ZERO_RETURN.
	 */
	case SSL_ERROR_ZERO_RETURN:
	case SSL_ERROR_SSL:
		diag_set(SSLError, "SSL_write(%zd), called on %s",
			 count, sio_socketname(io->fd));
		return IOSTREAM_ERROR;
	default:
		assert(err == SSL_ERROR_SYSCALL);
		if (errno == 0) {
			/*
			 * The remote end closed the socket for reading.
			 * The OpenSSL library treats this situation as
			 * a system error with errno = 0. We report it
			 * as EPIPE.
			 */
			errno = EPIPE;
		}
		diag_set(SocketError, sio_socketname(io->fd),
			 "SSL_write(%zd)", count);
		return IOSTREAM_ERROR;
	}
}

/** iostrem_vtab::writev */
static ssize_t
ssl_iostream_writev(struct iostream *io, const struct iovec *iov, int iovcnt)
{
	size_t n_written = 0;
	for (int i = 0; i < iovcnt; i++) {
		ssize_t ret = ssl_iostream_write(io, iov[i].iov_base,
						 iov[i].iov_len);
		if (ret < 0) {
			if (n_written > 0)
				break;
			return ret;
		}
		n_written += ret;
	}
	return n_written;
}

/** iostream_vtab::has_pending */
static bool
ssl_iostream_has_pending(struct iostream *io)
{
	const SSL *ssl = io->data;
#if OPENSSL_VERSION_NUMBER < 0x10100000L || defined(LIBRESSL_VERSION_NUMBER)
	return SSL_pending(ssl) > 0;
#else
	return SSL_has_pending(ssl) == 1;
#endif
}

static const struct iostream_vtab ssl_iostream_vtab = {
	/* .destroy = */ ssl_iostream_destroy,
	/* .read = */ ssl_iostream_read,
	/* .write = */ ssl_iostream_write,
	/* .writev = */ ssl_iostream_writev,
	/* .has_pending = */ ssl_iostream_has_pending,
};
