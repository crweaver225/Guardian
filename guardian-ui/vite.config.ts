import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

const API_PREFIXES = [
  '/complete', '/reason', '/chat', '/agent', '/health',
  '/audit', '/auth', '/analytics', '/admin', '/screen',
]

export default defineConfig({
  plugins: [react()],
  server: {
    port: 5173,
    proxy: Object.fromEntries(
      API_PREFIXES.map((prefix) => [
        prefix,
        {
          target: process.env.VITE_API_URL ?? 'http://localhost:8000',
          changeOrigin: true,
        },
      ])
    ),
  },
})
