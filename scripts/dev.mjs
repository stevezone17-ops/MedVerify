#!/usr/bin/env node
/**
 * MedVerify Unified Cross-Platform Development Launcher (`npm run dev` from project root)
 *
 * 1. Validates Python 3.10+, Node.js, and .env files.
 * 2. Detects or creates backend/.venv and installs missing backend dependencies.
 * 3. Installs missing frontend dependencies.
 * 4. Starts FastAPI backend on 127.0.0.1:8001 (or reuses MedVerify instance) and waits for /health/live.
 * 5. Starts Vite frontend on 127.0.0.1:5173.
 * 6. Gracefully terminates spawned child processes on SIGINT / SIGTERM.
 */

import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT_DIR = path.resolve(__dirname, '..');
const BACKEND_DIR = path.join(ROOT_DIR, 'backend');
const FRONTEND_DIR = path.join(ROOT_DIR, 'frontend');
const LOGS_DIR = path.join(ROOT_DIR, 'logs');
const isWin = process.platform === 'win32';

fs.mkdirSync(LOGS_DIR, { recursive: true });

const spawnedChildren = [];
let shuttingDown = false;

function shutdown(signal = 'SIGINT') {
  if (shuttingDown) return;
  shuttingDown = true;
  console.log(`\n[MedVerify] Received ${signal}. Gracefully stopping services...`);
  for (const child of spawnedChildren) {
    if (!child || child.killed) continue;
    try {
      if (isWin && child.pid) {
        spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], { stdio: 'ignore' });
      } else {
        child.kill('SIGTERM');
      }
    } catch {}
  }
  process.exit(0);
}

process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));

function findSystemPython() {
  for (const cmd of isWin ? ['python', 'py'] : ['python3', 'python']) {
    const res = spawnSync(cmd, ['-c', 'import sys; assert sys.version_info >= (3, 10)'], { stdio: 'ignore' });
    if (res.status === 0) return cmd;
  }
  return null;
}

function getVenvPython(venvDir) {
  return isWin
    ? path.join(venvDir, 'Scripts', 'python.exe')
    : path.join(venvDir, 'bin', 'python');
}

function ensureEnvFiles() {
  const bEnv = path.join(BACKEND_DIR, '.env');
  const bEx = path.join(BACKEND_DIR, '.env.example');
  if (!fs.existsSync(bEnv) && fs.existsSync(bEx)) {
    fs.copyFileSync(bEx, bEnv);
    console.log('[MedVerify] Created backend/.env from backend/.env.example');
  }
  const fEnv = path.join(FRONTEND_DIR, '.env');
  const fEx = path.join(FRONTEND_DIR, '.env.example');
  if (!fs.existsSync(fEnv)) {
    if (fs.existsSync(fEx)) fs.copyFileSync(fEx, fEnv);
    else fs.writeFileSync(fEnv, 'VITE_API_URL=\n', 'utf-8');
    console.log('[MedVerify] Created frontend/.env');
  }
}

function ensureBackendVenvAndDeps(sysPy) {
  const primaryVenv = path.join(BACKEND_DIR, '.venv');
  const candidates = [primaryVenv, path.join(BACKEND_DIR, 'venv'), path.join(ROOT_DIR, '.venv-backend')];
  let selectedVenv = candidates.find((v) => {
    const py = getVenvPython(v);
    if (!fs.existsSync(py)) return false;
    const r = spawnSync(py, ['-c', 'import sys; assert sys.version_info >= (3, 10)'], { stdio: 'ignore' });
    return r.status === 0;
  });

  if (!selectedVenv) {
    console.log(`[MedVerify] Creating Python virtual environment at ${primaryVenv}...`);
    const mk = spawnSync(sysPy, ['-m', 'venv', primaryVenv], { stdio: 'inherit' });
    if (mk.status !== 0) throw new Error('Failed to create Python virtual environment.');
    selectedVenv = primaryVenv;
  }

  const venvPy = getVenvPython(selectedVenv);
  const reqFile = path.join(BACKEND_DIR, 'requirements.txt');
  const marker = path.join(selectedVenv, '.requirements.sha256');
  const reqHash = crypto.createHash('sha256').update(fs.readFileSync(reqFile)).digest('hex');

  let depsOk = false;
  if (fs.existsSync(marker) && fs.readFileSync(marker, 'utf-8').trim() === reqHash) {
    const chk = spawnSync(venvPy, ['-c', 'import fastapi, uvicorn, pymongo, pydantic, pydantic_settings, jose, passlib, dotenv'], { stdio: 'ignore' });
    depsOk = chk.status === 0;
  }

  if (!depsOk) {
    console.log('[MedVerify] Installing missing backend dependencies...');
    const pip = spawnSync(venvPy, ['-m', 'pip', 'install', '-r', reqFile], { stdio: 'inherit' });
    if (pip.status !== 0) throw new Error('Failed to install backend dependencies.');
    fs.writeFileSync(marker, reqHash, 'utf-8');
  }
  return venvPy;
}

function ensureFrontendDeps() {
  const viteBin = path.join(FRONTEND_DIR, 'node_modules', '.bin', isWin ? 'vite.cmd' : 'vite');
  if (!fs.existsSync(viteBin)) {
    console.log('[MedVerify] Installing frontend dependencies...');
    const npmCmd = isWin ? 'npm.cmd' : 'npm';
    const res = spawnSync(npmCmd, ['install'], { cwd: FRONTEND_DIR, stdio: 'inherit', shell: isWin });
    if (res.status !== 0) throw new Error('npm install failed in frontend.');
  }
}

async function isBackendAlive() {
  try {
    const res = await fetch('http://127.0.0.1:8001/health/live', { signal: AbortSignal.timeout(2000) });
    if (!res.ok) return false;
    const data = await res.json();
    return data?.status === 'alive' && data?.service === 'medverify-api';
  } catch {
    return false;
  }
}

async function waitForBackend(timeoutMs = 45000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (await isBackendAlive()) return true;
    await new Promise((r) => setTimeout(r, 600));
  }
  return false;
}

async function main() {
  console.log('[MedVerify] Initializing unified development environment...');
  const sysPy = findSystemPython();
  if (!sysPy) throw new Error('Python 3.10+ is required on PATH.');

  ensureEnvFiles();
  const venvPy = ensureBackendVenvAndDeps(sysPy);
  ensureFrontendDeps();

  if (await isBackendAlive()) {
    console.log('[MedVerify] Backend already running on http://127.0.0.1:8001');
  } else {
    console.log('[MedVerify] Starting FastAPI backend on http://127.0.0.1:8001...');
    const backend = spawn(
      venvPy,
      ['-m', 'uvicorn', 'app.main:app', '--app-dir', BACKEND_DIR, '--host', '127.0.0.1', '--port', '8001'],
      { cwd: BACKEND_DIR, stdio: 'inherit' }
    );
    spawnedChildren.push(backend);
    backend.on('exit', (code) => {
      if (!shuttingDown) {
        console.error(`[MedVerify] Backend exited with code ${code}`);
        shutdown('BACKEND_EXIT');
      }
    });

    const live = await waitForBackend(45000);
    if (!live) throw new Error('Backend failed to become live on http://127.0.0.1:8001 within 45s.');
  }

  console.log('[MedVerify] Starting Vite frontend on http://127.0.0.1:5173...');
  const npmCmd = isWin ? 'npm.cmd' : 'npm';
  const frontend = spawn(
    npmCmd,
    ['run', 'dev', '--', '--host', '127.0.0.1', '--port', '5173'],
    { cwd: FRONTEND_DIR, stdio: 'inherit', shell: isWin }
  );
  spawnedChildren.push(frontend);
  frontend.on('exit', (code) => {
    if (!shuttingDown) {
      console.error(`[MedVerify] Frontend exited with code ${code}`);
      shutdown('FRONTEND_EXIT');
    }
  });

  console.log('\n=================================================================');
  console.log('  MedVerify Frontend : http://127.0.0.1:5173');
  console.log('  MedVerify Backend  : http://127.0.0.1:8001');
  console.log('  Press Ctrl+C to gracefully stop both services.');
  console.log('=================================================================\n');
}

main().catch((err) => {
  console.error('[MedVerify] Startup error:', err.message);
  shutdown('ERROR');
});
