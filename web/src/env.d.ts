/// <reference types="vite/client" />

interface ImportMetaEnv {
  readonly VITE_BIND_API_ORIGIN?: string;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
}

declare module "*.svg?raw" {
  const svg: string;
  export default svg;
}
