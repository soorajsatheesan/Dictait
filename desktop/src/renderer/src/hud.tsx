import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import { MotionConfig } from 'motion/react'
import '@fontsource-variable/geist'
import './styles/base.css'
import './styles/hud.css'
import { Island } from './hud/Island'
import { initApi } from './lib/store'

// Design previews can paint a desktop behind the island: ?backdrop=light|dark
const backdrop = new URLSearchParams(location.search).get('backdrop')
if (backdrop) document.body.dataset.backdrop = backdrop

const mount = () => createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <MotionConfig reducedMotion="user">
      <Island />
    </MotionConfig>
  </StrictMode>
)
if (window.dictait && !window.dictait.preview) mount()
else void initApi().then(mount)
