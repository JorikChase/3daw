//! The collab schema moved into core (R27 H1: `core.schema`); the prototype keeps its name.
const s = @import("core").schema;
pub const Dump = s.Dump;
pub const Kind = s.Kind;
pub const Ops = s.Ops;
pub const Reader = s.Reader;
pub const canonical = s.canonical;
pub const diff = s.diff;
pub const materialize = s.materialize;
pub const mediaOps = s.mediaOps;
pub const overlay = s.overlay;
pub const projectFields = s.projectFields;
