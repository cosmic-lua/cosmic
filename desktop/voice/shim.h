// Forced into each C++ file of transcribe.cpp and ggml: what the C++ library of wasm32-wasi leaves out, for one thread and
// the one file that is ever read, the model, which lies in memory.
#pragma once
#include <condition_variable>
#include <cstdio>
#include <exception>
#include <filesystem>
#include <functional>
#include <ios>
#include <mutex>
#include <stdexcept>
#include <string>

extern "C" FILE *voice_model (void);

// In place of std::ifstream.
struct InFile {
  FILE *f = nullptr;
  size_t got = 0;
  bool ok = false;
  InFile(const std::filesystem::path &, std::ios::openmode how = std::ios::in) : f(voice_model()), ok(f) {
    if (f && (how & std::ios::ate)) fseeko(f, 0, SEEK_END);
  }
  InFile(const InFile &) = delete;
  ~InFile() { close(); }
  void close() { if (f) fclose(f); f = nullptr; }
  InFile &read(char *to, std::streamsize n) {
    got = f ? fread(to, 1, n, f) : 0;
    if (got != (size_t) n) ok = false;
    return *this;
  }
  std::streamsize gcount() const { return got; }
  InFile &seekg(long long at, std::ios::seekdir from = std::ios::beg) {
    if (!f || fseeko(f, at, from == std::ios::beg ? SEEK_SET : from == std::ios::end ? SEEK_END : SEEK_CUR)) ok = false;
    return *this;
  }
  long long tellg() { return f ? ftello(f) : -1; }
  bool good() const { return ok; }
  bool fail() const { return !ok; }
  bool is_open() const { return f; }
  bool eof() const { return f && feof(f); }
  explicit operator bool() const { return ok; }
  bool operator!() const { return !ok; }
};

// In place of std::ofstream, which only the engine's own debugging uses.
struct NoFile {
  template <class... A> NoFile(A...) {}
  bool operator!() const { return true; }
  void write(const char *, long) {}
  void precision(int) {}
  template <class T> NoFile &operator<<(const T &) { return *this; }
};

namespace std {
  struct mutex { void lock() {} void unlock() {} bool try_lock() { return true; } };
  struct thread {
    thread() {}
    template <class F, class... A> explicit thread(F &&f, A &&...a) { std::invoke(std::forward<F>(f), std::forward<A>(a)...); }
    bool joinable() const { return false; }
    void join() {}
    static unsigned hardware_concurrency() { return 1; }
  };
}
