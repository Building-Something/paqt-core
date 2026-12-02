import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import express from 'express';
import { groqProxyHandler, initKey } from './groqProxy.mjs';
import { partnerReportHandler } from './partner.mjs';

const distPath = fileURLToPath(new URL('../dist', import.meta.url));
const indexHtmlPath = join(distPath, 'index.html');
const port = process.env.PORT || 3001;

const configured = initKey();

const app = express();

app.disable('x-powered-by');

app.use((req, res, next) => {
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Referrer-Policy', 'no-referrer');
  next();
});

app.get('/api/health', (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  res.json({ configured });
});

app.use('/api/groq', groqProxyHandler);

app.get('/api/partner/report/:token', partnerReportHandler);

app.use('/api', (req, res) => {
  res.status(404).json({ error: { code: 'not_found', message: 'Unknown API route.' } });
});

if (existsSync(distPath)) {
  app.use(express.static(distPath));

  app.use((req, res, next) => {
    if (req.method === 'GET' && req.accepts('html')) {
      if (req.path.startsWith('/partner/')) {
        res.setHeader('X-Robots-Tag', 'noindex, nofollow, noarchive');
      }
      res.sendFile(indexHtmlPath);
      return;
    }
    next();
  });
}

app.listen(port, () => {
  console.log(`[paqt] server listening on http://localhost:${port}`);
  console.log(
    `[paqt] groq ${configured ? 'configured' : 'NOT configured (set GROQ_API_KEY)'}`,
  );
  console.log(
    `[paqt] serving ${existsSync(distPath) ? 'dist/' : 'API only (dist/ not built)'}`,
  );
});