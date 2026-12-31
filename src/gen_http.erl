%%%-------------------------------------------------------------------
%% @doc
%% Generic HTTP server behaviour.
%%
%% Provides a common interface for implementing HTTP servers using
%% callback modules and an OTP supervision tree.
%%
%% The callback module defines application-specific initialization
%% and HTTP request handling logic.
%%
%% This module also provides utility functions for constructing
%% HTTP/1.1 responses, formatting headers and status codes.
%% @end
%%%-------------------------------------------------------------------

-module(gen_http).

%% API
-export([start_link/3]).
%% HTTP utilities
-export([build_response/3, format_headers/1, format_status/1]).

-export_type([header/0, headers/0, options/0, request/0, response/0, status_code/0]).

%%====================================================================
%% Behaviour callbacks
%%====================================================================

%% @doc Initializes connection-specific user data.
-callback init(Args :: term()) -> {ok, UserData :: term()} | {error, Reason :: term()}.
%% @doc Handles an HTTP GET request.
-callback get(Request :: request(), Headers :: headers(), UserData :: term()) ->
                 response().
%% @doc Handles an HTTP PUT request.
-callback put(Request :: request(),
              Headers :: headers(),
              Body :: binary(),
              UserData :: term()) ->
                 response().
%% @doc Handles an HTTP DELETE request.
-callback delete(Request :: request(), Headers :: headers(), UserData :: term()) ->
                    response().

%%====================================================================
%% Types
%%====================================================================

%% An HTTP header represented as a name-value pair.
-type header() :: {iodata(), iodata()}.
%% A list of HTTP headers.
-type headers() :: [header()].
%% Server configuration with a required port and an optional IP address.
-type options() :: #{ip => inet:ip_address(), port := inet:port_number()}.
%% An HTTP request parsed by the Erlang runtime.
-type request() :: erlang:http_request().
%% A serialized HTTP response.
-type response() :: iodata().
%% An HTTP status code in the range from 100 to 599.
-type status_code() :: 100..599.

%%====================================================================
%% API
%%====================================================================

%% @doc Starts the HTTP server supervision tree with a callback module, options and callback arguments.
-spec start_link(module(), options(), term()) -> supervisor:startlink_ret().
start_link(Callback, Options, Args) ->
    IP = maps:get(ip, Options, undefined),
    Port = maps:get(port, Options),
    gen_http_sup:start_link(Callback, IP, Port, Args).

%%====================================================================
%% HTTP utilities
%%====================================================================

%% @doc Constructs an HTTP/1.1 response with an automatically calculated Content-Length header.
-spec build_response(status_code(), headers(), iodata()) -> response().
build_response(Code, Headers, Body) ->
    [io_lib:format("HTTP/1.1 ~s\r\n~sContent-Length: ~w\r\n\r\n",
                   [format_status(Code), format_headers(Headers), iolist_size(Body)]),
     Body].

%% @doc Formats HTTP headers as an iolist of CRLF-terminated header lines.
-spec format_headers(headers()) -> iolist().
format_headers([]) ->
    [];
format_headers([{Header, Value} | Headers]) ->
    [io_lib:format("~s: ~s\r\n", [Header, Value]) | format_headers(Headers)].

%% @doc Formats an HTTP status code with its reason phrase, if available.
-spec format_status(status_code()) -> string().
format_status(100) ->
    "100 Continue";
format_status(200) ->
    "200 OK";
format_status(201) ->
    "201 Created";
format_status(204) ->
    "204 No Content";
format_status(400) ->
    "400 Bad Request";
format_status(404) ->
    "404 Not Found";
format_status(405) ->
    "405 Method Not Allowed";
format_status(411) ->
    "411 Length Required";
format_status(500) ->
    "500 Internal Server Error";
format_status(501) ->
    "501 Not Implemented";
format_status(Code) ->
    integer_to_list(Code) ++ " ".
