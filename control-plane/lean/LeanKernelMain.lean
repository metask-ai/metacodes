import LeanKernel.FormalEntry
import LeanKernel.ProjectHarnessEntry

def main (args : List String) : IO UInt32 :=
  match args with
  | "formal" :: rest => FormalEntry.run rest
  | "project-harness" :: rest => ProjectHarnessEntry.run rest
  | _ => do
      IO.eprintln "usage: metacodes-lean-kernel <formal|project-harness>"
      return 64
