# Third-party notices

ValueRecord adapts selected SQL AST, visitor, collector, clause, and predicate builder code from Active Record and Arel in Ruby on Rails. ValueRecord ships this notice inside the gem alongside `LICENSE.txt` and `README.md`.

## Ruby on Rails (Active Record and Arel)

- Repository: `https://github.com/rails/rails`
- Upstream path: `activerecord/`
- Tag: `v8.1.4.1`
- Commit: `3f290b759c8e2ffe7c257951b1255740751355e4`
- License: MIT

Adapted source files live under `lib/value_record/` (specifically `lib/value_record/arel/` and `lib/value_record/relation/`). Each adapted file includes a header recording the pinned Rails release, commit SHA, exact upstream path, MIT license reference, and local changes.

### Upstream license text (`activerecord/MIT-LICENSE`)

```text
Copyright (c) David Heinemeier Hansson

Arel originally copyright (c) 2007-2016 Nick Kallen, Bryan Helmkamp, Emilio Tagua, Aaron Patterson

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```
