export * from './binding';

export interface ResolveOptions {
  platform?: string;
  arch?: string;
}

export interface AgentCoreBundle {
  root: string;
  package: string;
  version: string;
  manifestPath: string;
  addonPath: string;
  manifest: {
    version: string;
    target: { id: string; os: string; architecture: string; abi: string; zig_target: string; rust_target: string };
    link: { requires_c_runtime: boolean; system_libraries: string[]; system_frameworks: string[] };
    contract: { binary_abi_version: number; binary_abi_revision: number };
    shared_library: { path: string; entry_point: string };
    [key: string]: unknown;
  };
  target: string;
  includeDir: string;
  libDir: string;
  binDir: string;
  bindingsDir: string;
  sharedLibrary: string;
}

export function resolve(options?: ResolveOptions): AgentCoreBundle;
