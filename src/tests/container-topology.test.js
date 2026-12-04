// @vitest-environment node
import { readFileSync } from 'node:fs'
import { fileURLToPath, URL } from 'node:url'

import { describe, expect, it } from 'vitest'

const root = fileURLToPath(new URL('../../', import.meta.url))
const read = (relativePath) => readFileSync(`${root}${relativePath}`, 'utf8')

describe('容器运行拓扑契约', () => {
  it('运行镜像只启动 API，不再内置 Nginx', () => {
    const dockerfile = read('Dockerfile')

    expect(dockerfile).not.toMatch(/apt-get install[^\n]*\bnginx\b/)
    expect(dockerfile).not.toContain('EXPOSE 80 8080')
    expect(dockerfile).not.toMatch(/CMD[^\n]*\bnginx\b/)
    expect(dockerfile).toContain('uvicorn app.main:app')
  })

  it('两套 Compose 都由独立 Nginx 服务代理 api:8080', () => {
    for (const composeFile of ['docker-compose.yml', 'docker-compose.prod.yml']) {
      const compose = read(composeFile)

      expect(compose).toContain('image: nginx:alpine')
      expect(compose).toContain('configs/nginx-upstream-compose.conf')
      expect(compose).not.toContain('configs/nginx-upstream-local.conf')
    }

    const upstream = read('configs/nginx-upstream-compose.conf')
    expect(upstream).toContain('server api:8080;')
  })

  it('宿主机启动脚本安装本地上游配置', () => {
    const startScript = read('scripts/start.sh')

    expect(startScript).toContain('configs/nginx-upstream-local.conf')
    expect(startScript).toContain('/etc/nginx/conf.d/upstream.conf')
    expect(read('configs/nginx.conf')).toContain(
      'include /etc/nginx/conf.d/upstream.conf;',
    )
  })

  it('后端进程只绑定回环，对外统一由 Nginx 或 Vite 代理', () => {
    const expectLoopback = (script, flag, address) => {
      const source = read(script)

      expect(source, `${script} 应绑定回环`).toContain(`${flag} ${address}`)
      expect(source, `${script} 不应绑定所有网卡`).not.toMatch(
        new RegExp(`${flag}\\s+0\\.0\\.0\\.0`),
      )
    }

    expectLoopback('scripts/dev.sh', '--host', '127.0.0.1')
    expectLoopback('scripts/start-backend.sh', '--host', '127.0.0.1')
    expectLoopback('scripts/start.sh', '--bind', '127.0.0.1:8080')

    const makefile = read('Makefile')
    expect(makefile).toContain('--host 127.0.0.1')
    expect(makefile).toContain('--bind 127.0.0.1:8000')
    expect(makefile).not.toMatch(/(--host|--bind)\s+0\.0\.0\.0/)
  })
})
