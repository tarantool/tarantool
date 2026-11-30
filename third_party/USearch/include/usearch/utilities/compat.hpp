/* SPDX-License-Identifier: Apache-2.0
 * Copyright 2026, Tarantool AUTHORS.
 */
/** C++20 facilities used by the RAM index, including their libstdc++ 9 equivalents. */
#pragma once
#include <array>
#include <atomic>
#include <bit>
#include <cassert>
#include <cstddef>
#include <memory>
#include <type_traits>
#include <utility>

#if !defined(_GLIBCXX_RELEASE) || _GLIBCXX_RELEASE != 9
#include <compare>
#include <concepts>
#include <span>

namespace unum::usearch {
namespace compat = ::std;
} // namespace unum::usearch
#else
namespace unum::usearch::compat {
template <typename T, typename U>
concept same_as = std::is_same_v<T, U> && std::is_same_v<U, T>;
template <typename T, typename U>
concept convertible_to = std::is_convertible_v<T, U> && requires { static_cast<U>(std::declval<T>()); };
template <typename T>
concept unsigned_integral = std::is_integral_v<T> && std::is_unsigned_v<T>;
template <typename T>
concept default_initializable = std::is_nothrow_destructible_v<T> && std::is_default_constructible_v<T> &&
                                requires { T {}; ::new T; };
template <typename T>
concept move_constructible = std::is_nothrow_destructible_v<T> && std::is_move_constructible_v<T> &&
                             convertible_to<T, T>;
template <typename T>
concept copy_constructible = move_constructible<T> && std::is_constructible_v<T, T&> &&
                             std::is_copy_constructible_v<T> && std::is_constructible_v<T, T const> &&
                             convertible_to<T&, T> && convertible_to<T const&, T> && convertible_to<T const, T>;

template <typename T>
constexpr int bit_width(T value) noexcept { return static_cast<int>(std::log2p1(value)); }
template <typename T>
constexpr auto bit_floor(T value) noexcept { return std::floor2(value); }

template <typename T, typename... Args>
T* construct_at(T* ptr, Args&&... args) {
    return ::new (static_cast<void*>(ptr)) T(std::forward<Args>(args)...);
}

inline constexpr std::size_t dynamic_extent = static_cast<std::size_t>(-1);
template <std::size_t N>
struct span_extent {
    static constexpr std::size_t size() noexcept { return N; }
    constexpr explicit span_extent([[maybe_unused]] std::size_t n) noexcept { assert(n == N); }
};
template <>
struct span_extent<dynamic_extent> {
    std::size_t count;
    constexpr std::size_t size() const noexcept { return count; }
    constexpr explicit span_extent(std::size_t n) noexcept : count(n) {}
};

/** Borrowed contiguous elements. A fixed extent takes no storage in the view. */
template <typename T, std::size_t N = dynamic_extent>
class span : private span_extent<N> {
    T* ptr;
    template <typename U>
    static constexpr bool compatible = std::is_convertible_v<U (*)[], T (*)[]>;
  public:
    using span_extent<N>::size;
    constexpr span() noexcept requires (N == 0 || N == dynamic_extent) : span_extent<N>(0), ptr(nullptr) {}
    template <typename U> requires compatible<U>
    constexpr span(U* data, std::size_t count) noexcept : span_extent<N>(count), ptr(data) {}
    template <typename U, std::size_t M> requires (compatible<U> && (N == dynamic_extent || N == M))
    constexpr span(U (&data)[M]) noexcept : span(data, M) {}
    template <typename U, std::size_t M> requires (compatible<U> && (N == dynamic_extent || N == M))
    constexpr span(std::array<U, M>& array) noexcept : span(array.data(), M) {}
    template <typename U, std::size_t M> requires (compatible<U const> && (N == dynamic_extent || N == M))
    constexpr span(std::array<U, M> const& array) noexcept : span(array.data(), M) {}
    template <typename U, std::size_t M> requires (compatible<U> && (N == dynamic_extent || N == M))
    constexpr span(span<U, M> other) noexcept : span(other.data(), other.size()) {}

    template <typename R> requires (N == dynamic_extent && requires (R& r) {
        requires compatible<std::remove_pointer_t<decltype(r.data())>>;
        r.size();
    })
    constexpr span(R& range) noexcept : span(range.data(), range.size()) {}

    constexpr T* data() const noexcept { return ptr; }
    constexpr T* begin() const noexcept { return ptr; }
    constexpr T* end() const noexcept { return ptr + size(); }
    constexpr T& front() const noexcept { return *ptr; }
    constexpr T& operator[](std::size_t i) const noexcept { return ptr[i]; }
    constexpr bool empty() const noexcept { return size() == 0; }
    constexpr std::size_t size_bytes() const noexcept { return size() * sizeof(T); }
    constexpr span<T> subspan(std::size_t offset, std::size_t count = dynamic_extent) const noexcept {
        assert(offset <= size() && (count == dynamic_extent || count <= size() - offset));
        return {ptr + offset, count == dynamic_extent ? size() - offset : count};
    }
    constexpr span<T> first(std::size_t count) const noexcept { return subspan(0, count); }
};

template <typename T>
span(T*, std::size_t) -> span<T>;

/** Atomic operations on the index's existing integer words. */
template <typename T>
class atomic_ref {
    T* ptr;
  public:
    explicit atomic_ref(T& word) noexcept : ptr(&word) {}
    T load(std::memory_order order) const noexcept { return __atomic_load_n(ptr, static_cast<int>(order)); }
    void store(T value, std::memory_order order) const noexcept {
        __atomic_store_n(ptr, value, static_cast<int>(order));
    }
    T exchange(T value, std::memory_order order) const noexcept {
        return __atomic_exchange_n(ptr, value, static_cast<int>(order));
    }
    bool compare_exchange_weak(T& expected, T desired, std::memory_order success,
                               std::memory_order failure) const noexcept {
        return __atomic_compare_exchange_n(ptr, &expected, desired, true, static_cast<int>(success),
                                           static_cast<int>(failure));
    }
    bool compare_exchange_strong(T& expected, T desired, std::memory_order success,
                                 std::memory_order failure) const noexcept {
        return __atomic_compare_exchange_n(ptr, &expected, desired, false, static_cast<int>(success),
                                           static_cast<int>(failure));
    }
    bool compare_exchange_weak(T& expected, T desired, std::memory_order order) const noexcept {
        return compare_exchange_weak(expected, desired, order, failure_order(order));
    }
    bool compare_exchange_strong(T& expected, T desired, std::memory_order order) const noexcept {
        return compare_exchange_strong(expected, desired, order, failure_order(order));
    }
    T fetch_add(T v, std::memory_order order) const noexcept {
        return __atomic_fetch_add(ptr, v, static_cast<int>(order));
    }
    T fetch_sub(T v, std::memory_order order) const noexcept {
        return __atomic_fetch_sub(ptr, v, static_cast<int>(order));
    }
    T fetch_and(T v, std::memory_order order) const noexcept {
        return __atomic_fetch_and(ptr, v, static_cast<int>(order));
    }
    T fetch_or(T v, std::memory_order order) const noexcept {
        return __atomic_fetch_or(ptr, v, static_cast<int>(order));
    }
  private:
    static constexpr std::memory_order failure_order(std::memory_order order) noexcept {
        return order == std::memory_order_release ? std::memory_order_relaxed :
               order == std::memory_order_acq_rel ? std::memory_order_acquire : order;
    }
};
} // namespace unum::usearch::compat
#endif
