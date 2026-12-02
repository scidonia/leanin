# H1 core contract

`LeanIn.Http.Core` is the runtime-neutral HTTP/1.1 core: the request parser, the response writer, the
connection machine, and the parsed response head. It imports only `Std`. `LeanIn.Http.H1` re-exports the core
under the existing `LeanIn.Http.H1` namespace, and `LeanIn.Http` is the public route that re-exports the H1
codec together with the runtime-bound HTTP modules (`Contract`, `Server`, `StdHandler`, `Compat`, `Stock`).

These checks are pure: byte literals in, parsed structures out, and one compile-time reading of the import
closure. No socket, clock or network is reached.

## CORE1 — a response head parses through the public route

**Actor:** a downstream HTTP client that imports `LeanIn.Http`.

**Given:** the response-head bytes `HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\r\n`.

**When:** it calls `LeanIn.Http.H1.parseResponseHead` on those bytes at offset `0` with the default `Limits`.

**Then:** the call returns `.ok` with a parsed head whose `version` is `.v11`, whose `status` is `404`, whose
`reason` resolves to `Not Found`, and whose `Content-Length` header value, read through `contentLength?`, is
`some 3`. The check reads these fields off the parsed structure; it does not search rendered text for them.

**Why:** a client written against the published module decodes the status line and headers before it reads a
body.

The response-parser surface is:

- `structure ParsedResponseHead` with fields `buf : ByteArray`, `version : Version`, `status : Nat`,
  `reason : Slice`, and `headers : Array (Slice × Slice)`;
- `inductive ResponseHeadResult` with `incomplete`, `ok (head : ParsedResponseHead) (rest : Nat)`, and
  `failed (err : HeadError)`;
- `def parseResponseHead (buf : ByteArray) (pos : Nat) (limits : Limits) : ResponseHeadResult`.

`ResponseHead` and `encodeResponseHead` keep their present writer shape; the parsed response head is a
separate type. Reason and header name/value are views into the input buffer, as the request side's are.

**Command:** `nix develop -c bash tests/h1-core-contract.sh CORE1`.

## C1 — the core is runtime-neutral and carries the codec

**Actor:** a downstream library that imports only `LeanIn.Http.Core`.

**When:** the check walks Core's imports recursively and runs a probe that imports Core alone.

**Then:** Core's own import declarations are exactly `Std`; every repository module reached by the walk is
outside `LeanIn.` — the toolchain's `Std` imports end the walk — and the probe parses a request head, parses
the response head from CORE1's bytes, encodes a response head, and reads the framing helpers with their
expected values. The walk has an affirmative control in the same run: on `LeanIn.Http.StdHandler`, the same
walk reports `LeanIn.Http.Server`.

**Why:** a package that has no LeanIn runtime can depend on the codec, and codec behavior does not depend on
the runtime-bound adapter modules.

**Command:** `nix develop -c bash tests/h1-core-contract.sh C1`.

## C2 — the existing H1 names survive the extraction

**Actor:** an existing HTTP consumer that imports `LeanIn.Http.H1`.

**When:** the check compiles a witness naming the module's public declarations.

**Then:** `import LeanIn.Http.H1` resolves every declaration listed in the witness: the slice, method, version,
head, limits, error, result, parser, response-writer and machine names, including the namespaced helper defs
and every structure field and inductive constructor; and both explicit `ToString` instances, for `Method` and
for `Version`, synthesize (`#synth`, not just the `.toString` definitions).

**Why:** moving the declarations must not rename or drop the surface existing callers already use.

**Command:** `nix develop -c bash tests/h1-core-contract.sh C2`.

## C3 — the public route exposes the HTTP surface

**Actor:** a downstream HTTP client that imports `LeanIn.Http`, as `README.md` names the module.

**When:** the check compiles C2's full H1 witness, plus declarations from `Contract`, `Server`, `StdHandler`,
`Compat` and `Stock`, under `import LeanIn.Http`.

**Then:** `import LeanIn.Http` resolves the whole prior H1 surface through the root as well as all of them;
the root is an import facade, so each declaration resolves to the module that owns it rather than to a second
definition.

**Why:** the advertised route must work on its own, not only through the individual submodules.

**Command:** `nix develop -c bash tests/h1-core-contract.sh C3`.

## Limits

The checks are compile-time and pure. They do not serve a socket, do not exercise the connection machine's
events, and do not measure the parser. The import walk reads the Lake build tree: a module outside the
repository is taken as toolchain surface and ends that branch, which is what makes a `Std`-only core observable
without the toolchain's sources.
