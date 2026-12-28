# gen_http

A lightweight callback-based HTTP server library built with Erlang/OTP and Rebar3.

Each accepted TCP connection is handled by a separate `gen_server` process. A shared listening socket and an OTP supervisor coordinate connection workers, while a user-defined callback module handles HTTP requests.

## Features

- Process-based HTTP connection workers using `gen_server`
- OTP supervision tree
- Shared TCP listening socket and replacement acceptors
- HTTP request-line and header parsing using `{packet, http_bin}`
- Controlled socket message delivery using `{active, once}`
- Request body handling using raw TCP packets
- Callback-based HTTP method dispatch
- Support for `Expect: 100-continue` when a request body is expected
- Request body and header count limits
- HTTP error responses for invalid or unsupported requests
- Erlang Logger integration
- Rebar3 build workflow

## Architecture

```text
                         gen_http
                             |
                             v
                       gen_http_sup
                             |
                     TCP listening socket
                             |
                +------------+------------+
                |                         |
                v                         v
         gen_http_server           gen_http_server
        connection worker              acceptor
                |                         |
                v                         v
         HTTP request parsing       gen_tcp:accept/1
                |
                v
          Callback module
                |
                v
          HTTP response
                |
                v
          TCP connection
```

The `gen_http` module defines the callback interface used by the library.

The `gen_http_sup` module supervises HTTP connection workers. After accepting a connection, a worker starts a replacement acceptor to continue accepting new connections.

The `gen_http_server` module parses the request line, headers, and body, dispatches the completed request to the callback module, and sends the returned response to the client.

Each connection worker handles one HTTP request and then terminates, closing the accepted socket.

## Callback Interface

The library delegates request handling to a user-defined callback module. The connection worker initializes callback-specific state through `init/1` and passes that state to the corresponding HTTP method callback.

| Callback | HTTP method |
| --- | --- |
| `init/1` | Callback initialization |
| `get/3` | GET |
| `head/3` | HEAD |
| `delete/3` | DELETE |
| `post/4` | POST |
| `put/4` | PUT |
| `trace/4` | TRACE |
| `options/4` | OPTIONS |
| `other_methods/4` | Other methods |

The method callbacks return an `iodata()` HTTP response, which is sent to the client through `gen_tcp:send/2`.

## Request Handling

The connection worker receives the request line and headers using the Erlang HTTP packet parser. When a request body is expected, it switches the accepted socket to `{packet, raw}` and collects the number of bytes specified by `Content-Length`.

The completed request is dispatched to the corresponding callback function. The worker sends the response and closes the connection.

## Request Limits

The following limits are defined in `gen_http_server.erl`:

| Limit | Default |
| --- | --- |
| `MAX_BODY_SIZE` | 1048576 bytes (1 MiB) |
| `MAX_HEADERS` | 100 headers |

These limits are compile-time constants rather than application configuration options.

Invalid or duplicate `Content-Length` headers are rejected. Request bodies exceeding the configured limit are rejected with `413`, and requests containing `Transfer-Encoding` are rejected with `501`.

## Limitations

The library implements a limited HTTP request-handling model. Persistent connections, HTTP pipelining, and chunked transfer encoding are not supported. The current connection worker does not implement a request deadline or a global connection limit.

## Build

Compile the library with:

```bash
rebar3 compile
```

## Test

Use EUnit for unit tests and Common Test for integration tests:

```bash
rebar3 eunit
rebar3 ct
```

## Shell

Start an Erlang shell with the library available:

```bash
rebar3 shell
```

## License

See [LICENSE.md](LICENSE.md).