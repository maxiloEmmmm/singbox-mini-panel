import assert from 'node:assert/strict'
import { readFile, stat, unlink, writeFile } from 'node:fs/promises'
import { chromium } from 'playwright-core'

const base = 'http://127.0.0.1:9000'
const pid = Number(process.argv[2])
const mode = process.argv[3]
const direct = '192.168.32.154', left = '127.0.0.2', right = '127.0.0.3'

// 读取两跳记录，检查源地址和凭据隔离。示例：[right, left] -> 一次失败、一次回退。
async function verifyHops(peers, parallel = false) {
  const raw = (await readFile('events.log', 'utf8')).trim()
  const actual = raw ? raw.split('\n') : []
  const expected = peers.flatMap(peer => [peer + ' /start ok', peer + ' /list ok'])
  assert.deepEqual(parallel ? actual.sort() : actual, parallel ? expected.sort() : expected)
  await writeFile('events.log', '')
}

// 真实浏览器操作和 API 并发共用服务。示例：选择 home -> 订阅源看到 .3。
async function verify(page) {
  const login = await page.request.post(base + '/api/login', {data:{username:'fixture', password:'fixture-secret'}})
  const { token } = await login.json()
  const headers = {Authorization:'Bearer ' + token}
  await page.addInitScript(value => localStorage.setItem('sboxctl_token',value),token)
  await page.goto(base, {waitUntil:'domcontentloaded'})
  const main = page.getByRole('tab',{name:/^main /})
  const pane = page.locator('.ant-tabs-tabpane-active').filter({has:page.locator('.subscription-route')}).last()
  const route = pane.locator('.subscription-route')
  const edit = pane.getByRole('button',{name:/修\s*改/})
  const save = page.getByRole('button',{name:'保存并应用'})

  // 验证承载进程和全局出口未变。示例：仅改更新出口 -> 不重启。
  async function checkCurrent() {
    process.kill(pid,0)
    const state = await (await page.request.get('http://127.0.0.1:9090/proxies/current')).json()
    assert.equal(state.now,'static-left')
  }

  // 等待应用结果。示例：只改订阅出口 -> 不触发下载。
  async function apply() {
    await save.click()
    await page.getByRole('button',{name:'无改动'}).waitFor()
    await page.getByText('配置已生效',{exact:true}).waitFor()
    await checkCurrent()
    await verifyHops([])
  }

  // 调用订阅更新 API。示例：传 false -> 强制直连。
  async function update(name, proxy = true, status = 200) {
    const r = await page.request.post(base + '/api/subscription/update',{headers,data:{name,use_proxy:proxy}})
    assert.equal(r.status(),status,(await r.text()).slice(0,240))
    return (await r.json()).subscription_update
  }

  await verifyHops([direct,direct])
  await checkCurrent()
  const runtime = JSON.parse(await readFile('config.json','utf8'))
  const gateway = runtime.inbounds.find(e=>e.tag==='subscription-in')
  assert.equal(gateway.listen,'127.0.0.1')
  assert.equal((await stat('config.json')).mode & 0o777,0o600)
  const webState = await (await page.request.get(base+'/api/state',{headers})).text()
  for (const user of gateway.users) assert.ok(!webState.includes(user.password))
  await main.click()
  assert.match(await route.innerText(),/默认代理/)
  await edit.click()
  await page.getByRole('button',{name:'选择出口'}).click()
  const picker = page.getByRole('dialog').filter({hasText:'选择更新出口'})
  await picker.getByRole('tab',{name:/^动态 /}).click()
  await picker.getByRole('button',{name:/home/}).click()
  await page.getByRole('button',{name:'保存到临时配置'}).click()
  await save.waitFor()
  assert.match(await route.innerText(),/默认代理/)
  await pane.getByRole('button',{name:/^更\s*新$/}).click()
  await route.getByText(/本次使用 current/).waitFor()
  await verifyHops([left])
  await apply()
  await page.reload({waitUntil:'domcontentloaded'})
  await main.click()
  assert.match(await route.innerText(),/动态 \/ home/)
  await writeFile('hold','')
  const [a,b] = await Promise.all([update('main'),update('alt')])
  await unlink('hold')
  assert.deepEqual(a,{outbound:'group-home',fallback:false})
  assert.deepEqual(b,{outbound:'current',fallback:false})
  await verifyHops([right,left],true)
  await checkCurrent()

  await writeFile('bad-'+right,'')
  await pane.getByRole('button',{name:/^更\s*新$/}).click()
  await route.getByText('已回退到 current').waitFor()
  await verifyHops([right,left])
  const before = await readFile('state/subscriptions/main.json','utf8')
  await writeFile('bad-'+left,'')
  await update('main',true,502)
  await verifyHops([right,left])
  assert.equal(await readFile('state/subscriptions/main.json','utf8'),before)
  await update('alt',true,502)
  await verifyHops([left])
  await unlink('bad-'+left)
  // 客户端取消后不应再创建第二跳下载。示例：中止 B -> A 不收到请求。
  await writeFile('cancel','')
  await page.evaluate(headers => {
    window.abortUpdate = new AbortController()
    window.pendingUpdate = fetch('/api/subscription/update', {
      method:'POST',headers,signal:window.abortUpdate.signal,body:JSON.stringify({name:'main',use_proxy:true}),
    }).catch(e=>e.name)
  },headers)
  for (let i=0;i<100 && !(await readFile('events.log','utf8')).includes('/list');i++) await page.waitForTimeout(15)
  assert.equal(await page.evaluate(() => {
    window.abortUpdate.abort()
    return window.pendingUpdate
  }), 'AbortError')
  await page.waitForTimeout(100)
  await unlink('cancel')
  await page.waitForTimeout(150)
  await verifyHops([right])
  await unlink('bad-'+right)
  for (const failure of ['invalid-','empty-']) {
    await writeFile(failure+right,'')
    assert.deepEqual(await update('main'),{outbound:'current',fallback:true})
    await verifyHops([right,left])
    await unlink(failure+right)
  }

  await writeFile('dns.log','')
  await pane.getByRole('button',{name:'更新不走代理'}).click()
  await route.getByText('本次直连').waitFor()
  await verifyHops([direct])
  const dns = await readFile('dns.log','utf8')
  for (const host of ['feed','next']) assert.ok(dns.includes(host+'.netns.test from '+direct),dns)
  await writeFile('bad-'+direct,'')
  await update('main',false,502)
  await verifyHops([direct])
  await unlink('bad-'+direct)
  await edit.click()
  await page.getByRole('dialog').getByRole('button',{name:/清\s*空/}).click()
  await page.getByRole('button',{name:'保存到临时配置'}).click()
  await apply()
  assert.match(await route.innerText(),/默认代理/)
  assert.equal((await update('main')).outbound,'current')
  await verifyHops([left])
  await checkCurrent()
  // 订阅、静态和导入节点都能直接作为更新出口。
  for (const [tab, label, tag] of [
    [/^alt /,/pick/,'sub-alt-pick'],
    [/^静态 /,/right/,'static-right'],
    [/^local /,/offline/,'import-local-offline'],
  ]) {
    await edit.click()
    await page.getByRole('button',{name:'选择出口'}).click()
    await picker.getByRole('tab',{name:tab}).click()
    await picker.getByRole('button',{name:label}).click()
    await page.getByRole('button',{name:'保存到临时配置'}).click()
    await apply()
    assert.equal((await update('main')).outbound,tag)
    await verifyHops([right])
  }
  // 验证复用选择器的原入口仍独立。示例：动态出口选择 left -> 订阅保留 offline。
  await page.getByRole('tab',{name:/^动态出口 \(0\)/}).click()
  const dynamic = page.locator('.dynamic-outbound-pane')
  await dynamic.getByRole('button',{name:/添\s*加/}).click()
  await dynamic.getByRole('button',{name:'选择 backend'}).click()
  await page.getByRole('dialog').getByRole('button',{name:/left/}).click()
  await dynamic.getByText('静态 / left').first().waitFor()
  assert.match(await route.innerText(),/local \/ offline/)
  await dynamic.getByRole('button',{name:/删\s*除/}).click()
  await checkCurrent()
  console.log('PASS',mode)
}

const browser = await chromium.launch({executablePath:process.env.CHROME_EXECUTABLE_PATH || '/usr/bin/google-chrome',headless:true})
const page = await browser.newPage({viewport:{width:1600,height:1000}})
page.setDefaultTimeout(5000)
try {
  await verify(page)
} catch (error) {
  console.error((await page.locator('body').innerText()).slice(0,650))
  throw error
} finally {
  await browser.close()
}
