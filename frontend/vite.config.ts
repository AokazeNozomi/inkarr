import fs from 'node:fs';
import path from 'node:path';
import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import { defineConfig, type Plugin } from 'vite';

const SWAGGER_UI_FILES = ['swagger-ui.css', 'swagger-ui-bundle.js'] as const;

function bundleSelfHostedSwaggerUi(outDir: string): Plugin {
  return {
    name: 'bundle-self-hosted-swagger-ui',
    closeBundle() {
      const sourceDir = path.resolve(__dirname, 'node_modules/swagger-ui-dist');
      const targetDir = path.join(outDir, 'swagger-ui');
      fs.mkdirSync(targetDir, { recursive: true });
      for (const fileName of SWAGGER_UI_FILES) {
        fs.copyFileSync(path.join(sourceDir, fileName), path.join(targetDir, fileName));
      }
    },
  };
}

const OUT_DIR = path.resolve(__dirname, 'dist');

export default defineConfig({
  plugins: [react(), tailwindcss(), bundleSelfHostedSwaggerUi(OUT_DIR)],
  build: {
    outDir: OUT_DIR,
    emptyOutDir: true,
    sourcemap: false,
  },
  server: {
    port: 5173,
    proxy: {
      '/api': 'http://127.0.0.1:8092',
      '/api-docs': 'http://127.0.0.1:8092',
      '/swagger-ui': 'http://127.0.0.1:8092',
      '/healthz': 'http://127.0.0.1:8092',
    },
  },
});
