import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import '@fontsource-variable/geist'
import './styles/base.css'
import './styles/app.css'
import './styles/setup.css'
import { App } from './App'
import { initApi } from './lib/store'

const mount = () => createRoot(document.getElementById('root')!).render(<StrictMode><App /></StrictMode>)
if (window.dictait && !window.dictait.preview) mount()
else void initApi().then(mount)
