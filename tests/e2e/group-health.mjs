import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { chromium } from 'playwright-core'
import { readlinkSync } from 'node:fs'

const gateway = process.env.GW_PID
const ticket = process.env.PANEL_TICKET
assert.ok(ticket && Number(gateway) > 1)
assert.notEqual(readlinkSync('/proc/self/ns/net'),readlinkSync('/proc/'+gateway+'/ns/net'))

// 只操作隔离网关的夹具表。示例：block(true) -> 主节点丢包。
function block(failed) {
  const args = failed ? ['add','rule','inet','fixture','input','udp','dport','1081','counter','drop'] : ['flush','chain','inet','fixture','input']
  execFileSync('nsenter',['--target',gateway,'--net','nft',...args])
}

// 在不重新加载的同一 Web 视图核对两个组。示例：main 与 alt 同时显示 backup。
async function expectSelection(page, key) {
  await page.waitForFunction((name) => {
    const labels=Array.from(document.querySelectorAll('.group-item small'))
    return labels.length===2 && labels.every(el=>el.textContent.includes('担当') && el.textContent.includes(name))
  },key,{timeout:18000})
  console.log(await page.locator('.group-item small').allTextContents())
}

// 复用面板 E2E 的浏览器登录和网络空间。示例：原标签页等待切回 -> 两个组均显示 primary。
async function verify(page){
  await page.addInitScript((value) => localStorage.setItem('sboxctl_token',value),ticket)
  await page.goto('http://127.0.0.1:9000',{waitUntil:'domcontentloaded'})
  await page.getByRole('tab',{name:/^动态 \(/}).click()
  await expectSelection(page,'primary')
  const search=page.getByPlaceholder('临时探测 URL，留空使用默认')
  await search.fill('https://app.example.net/')
  block(true)
  // 主动探测失败由调度器决定是否切换，不等待下一轮定时器。
  const failure=await page.request.post('http://127.0.0.1:9000/api/node/probe',{
    headers:{Authorization:'Bearer '+ticket},data:{tag:'static-primary',url:''}
  })
  assert.equal(failure.status(),502)
  await expectSelection(page,'backup')
  block(false)
  await expectSelection(page,'primary')
  assert.equal(await search.inputValue(),'https://app.example.net/')
  await page.getByRole('button',{name:'无改动'}).waitFor({state:'visible'})
  console.log('group status rendered live')
}
const browser=await chromium.launch({executablePath:process.env.CHROME_EXECUTABLE_PATH||'/usr/bin/google-chrome',headless:true})
try {
  const page=await browser.newPage({viewport:{width:1440,height:960}})
  page.setDefaultTimeout(6000)
  try{await verify(page)}catch(error){console.error((await page.locator('body').innerText()).slice(0,620));throw error}
}finally{await browser.close()}
