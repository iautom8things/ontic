// Copy image: from the viewer, from the menu of a right click and with Cmd+C. What lands on the
// clipboard is the whole image as PNG, whatever kind it is and however small the page draws it.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const webkit = process.env.ONTIC_BROWSER === "webkit"
  const storageState = await page.context().storageState()
  // 640 by 400, red on the left and blue on the right. The JPEG says that it lies on its side.
  const files = {
    "image/webp": "UklGRs4EAABXRUJQVlA4WAoAAAAgAAAAfwIAjwEASUNDUMgBAAAAAAHIAAAAAAQwAABtbnRyUkdCIFhZWiAH4AABAAEAAAAAAABhY3NwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAA9tYAAQAAAADTLQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAlkZXNjAAAA8AAAACRyWFlaAAABFAAAABRnWFlaAAABKAAAABRiWFlaAAABPAAAABR3dHB0AAABUAAAABRyVFJDAAABZAAAAChnVFJDAAABZAAAAChiVFJDAAABZAAAAChjcHJ0AAABjAAAADxtbHVjAAAAAAAAAAEAAAAMZW5VUwAAAAgAAAAcAHMAUgBHAEJYWVogAAAAAAAAb6IAADj1AAADkFhZWiAAAAAAAABimQAAt4UAABjaWFlaIAAAAAAAACSgAAAPhAAAts9YWVogAAAAAAAA9tYAAQAAAADTLXBhcmEAAAAAAAQAAAACZmYAAPKnAAANWQAAE9AAAApbAAAAAAAAAABtbHVjAAAAAAAAAAEAAAAMZW5VUwAAACAAAAAcAEcAbwBvAGcAbABlACAASQBuAGMALgAgADIAMAAxADZWUDgg4AIAAJA+AJ0BKoACkAE+0WixUygmJKKgCDEAGglpbuF3YQyAGMnG8ABPfRtQ5xlAPdMxp9T/RtQ5xlAPdUE9F7AojdMT8i5zKoMEvc0u9CXuaXefKHOMoB7qfdQDodFx2B0XsCiN3DP9G1DnGUA8+gHQ5xlAPdT/RtQ5xlAPdT/RihgQD3U/0bUOcZQD3U/0bUOcXFzmVP9G1DnGUA91P9G1DnGUA0XOZU/0bUOcZQD3U/0bUOcZQDRczPU/0bUOcZQE9hMbUOcZQD3BDErZ6n+jahzjKAe6n+jahzjIcMStnqf6NqHOMoB7qf6NqHOMhwxK2ep/o2oc4ykSrU/0bUOcZO65mep/o2oc4ygHup/o2oc4yf6hiVs9T/RtQ5xlAPdT/RtQ5xkOGJWz1P9G1DnGUiVan+jahzjJ3XOZU/0bUOcZQD3U/0bUOcZQDRczPU/0bUOcZQD3U/0bUOcZP9QxK2ep/o2oc4ykSrU/0bUOcZO65zKn+jahzjKAe6n+jahzjKAaLnMqf6NqHOMoB7qf6NqHOMoBouZnqf6NqHOMoCewmNqHOMoB7ghiVs9T/RtQ5xlAPdT/RtQ5xkOGJWz1P9G1DnGUA91P9G1DnGQ4YlbPU/0bUOcZSJVqf6NqHOMndczPU/0bUOcZQD3U/0bUOcZP9QxK2ep/o2oc4uAAAP7/m1f/gyyKm//f//xvH6VvwK3wgalOYQQN3aHMIIG76Mp//4IL4grStuP/19L0gwnst8BbI3oXee6oJc3ee6oJc3ee6oJc3eViOJbYDc7W+O58mB2geK25qbnzBMhIBrOUmBYtPyrCfVsq9//SnAZYbfpUuCxXP/6VHQrWPd4lAElAKjuXbFd7fpUdCnf/0oAp493iVLjIW1AsmW4LX0WTAC7//SpcZC+fKyUVHQp3/9KAJPkVHcu2K5//So6Fax7vEoAkoBUdy7Yrvb9KjoU7/+lAFPHu8SpcZC2oFkwAAAA=",
    "image/jpeg": "/9j/4QAiRXhpZgAATU0AKgAAAAgAAQESAAMAAAABAAYAAAAAAAD/4AAQSkZJRgABAQAAAQABAAD/4gHYSUNDX1BST0ZJTEUAAQEAAAHIAAAAAAQwAABtbnRyUkdCIFhZWiAH4AABAAEAAAAAAABhY3NwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAA9tYAAQAAAADTLQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAlkZXNjAAAA8AAAACRyWFlaAAABFAAAABRnWFlaAAABKAAAABRiWFlaAAABPAAAABR3dHB0AAABUAAAABRyVFJDAAABZAAAAChnVFJDAAABZAAAAChiVFJDAAABZAAAAChjcHJ0AAABjAAAADxtbHVjAAAAAAAAAAEAAAAMZW5VUwAAAAgAAAAcAHMAUgBHAEJYWVogAAAAAAAAb6IAADj1AAADkFhZWiAAAAAAAABimQAAt4UAABjaWFlaIAAAAAAAACSgAAAPhAAAts9YWVogAAAAAAAA9tYAAQAAAADTLXBhcmEAAAAAAAQAAAACZmYAAPKnAAANWQAAE9AAAApbAAAAAAAAAABtbHVjAAAAAAAAAAEAAAAMZW5VUwAAACAAAAAcAEcAbwBvAGcAbABlACAASQBuAGMALgAgADIAMAAxADb/2wBDABALDA4MChAODQ4SERATGCgaGBYWGDEjJR0oOjM9PDkzODdASFxOQERXRTc4UG1RV19iZ2hnPk1xeXBkeFxlZ2P/2wBDARESEhgVGC8aGi9jQjhCY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2P/wAARCAGQAoADASIAAhEBAxEB/8QAFgABAQEAAAAAAAAAAAAAAAAAAAEF/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/EABYBAQEBAAAAAAAAAAAAAAAAAAAGBP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AMcBhVAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKAkVwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgCuQ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgJFcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIArkOAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoCRXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAK5DgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/9k=",
  }
  for (const width of [1512, 390]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390, viewport = {width, height: phone ? 844 : 900}
    const tab = await page.context().browser().newPage({storageState, viewport, colorScheme,
      hasTouch: phone, isMobile: phone, reducedMotion: "reduce", acceptDownloads: true})
    tab.setDefaultTimeout(10000)
    if (webkit)
      // Headless Safari has no clipboard to write to, so this keeps what the page would write.
      // As Safari does, it takes a write only within a tap or a key.
      await tab.addInitScript(() => {
        const write = async ([item]) => {
          if (navigator.userActivation && !navigator.userActivation.isActive) throw new Error("Not in a tap")
          window.kept = null
          window.kept = await item.getType("image/png")
        }
        Object.defineProperty(navigator, "clipboard", {value: {write, writeText: async () => {}}})
      })
    else await tab.context().grantPermissions(["clipboard-read", "clipboard-write"])
    const el = selector => tab.locator(selector)
    const check = (ok, why, data) => {
      if (!ok) throw Error([width, colorScheme, why, JSON.stringify(data)].join(" "))
    }
    const shot = name => tab.screenshot({path: proof + "/wave39-" + name + "-" + width + "-" + colorScheme + ".png"})
    let mime = null, broken = false
    await tab.route(url => /\/files\/a\/[^/?]+$/.test(url.pathname) && !url.search, route =>
      broken ? route.fulfill({status: 500}) :
        mime ? route.fulfill({contentType: mime, body: Buffer.from(files[mime], "base64")}) : route.continue())
    const clear = () => webkit ? tab.evaluate(() => { window.kept = null }) : tab.evaluate(() => navigator.clipboard.writeText("nothing"))
    // The image on the clipboard: its size and the color at its left and top, and right and bottom.
    const copied = async why => {
      for (let n = 0; n < 50; n++) {
        const found = await tab.evaluate(async webkit => {
          let blob = window.kept
          if (!webkit) {
            const [item] = await navigator.clipboard.read()
            blob = item?.types.includes("image/png") ? await item.getType("image/png") : null
          }
          if (!blob) return null
          const image = await createImageBitmap(blob), canvas = document.createElement("canvas")
          canvas.width = image.width
          canvas.height = image.height
          const ink = canvas.getContext("2d")
          ink.drawImage(image, 0, 0)
          const at = (x, y) => { const [r, , b] = ink.getImageData(x, y, 1, 1).data; return r > b ? "red" : "blue" }
          return [blob.type, image.width, image.height, at(9, 9), at(image.width - 9, image.height - 9)].join(" ")
        }, webkit)
        if (found) return found
        await tab.waitForTimeout(100)
      }
      check(false, why + ": nothing on the clipboard")
    }
    const turned = "image/png 400 640 red blue", wide = "image/png 640 400 red blue"
    try {
      await tab.goto(page.url())
      const thumb = el(".phx-connected #entries button[data-image]").first()
      await thumb.waitFor()
      await thumb.scrollIntoViewIfNeeded()
      await tab.waitForTimeout(600)
      const id = await thumb.getAttribute("id"), viewer = "#" + id.replace(/-open$/, "")
      const open = el(viewer + "[data-state=open]"), label = el(viewer + " [data-copy-label]")

      if (!phone) {
        mime = "image/webp"
        await clear()
        await thumb.click({button: "right"})
        await el("#msg-ctx-menu-menu").waitFor()
        const items = await el("#msg-ctx-menu [role=menuitem]").evaluateAll(all => all.map(item => item.innerText.trim()))
        check(items.slice(0, 3).join() === "Copy image,Open,Download" && items.length > 5, "The menu on an image", items)
        await shot("menu")
        await el("#msg-ctx-image-copy").click()
        check(await copied("From the thread") === wide, "From the thread", await copied("From the thread"))
        await el("#toasts").getByText("Copied image").waitFor()
        await shot("toast")

        await thumb.click({button: "right"})
        const download = tab.waitForEvent("download")
        await el("#msg-ctx-image-download").click()
        check((await download).suggestedFilename().startsWith("Schedules"), "Download", (await download).suggestedFilename())
        await thumb.click({button: "right"})
        await el("#msg-ctx-image-open").click()
      } else {
        mime = "image/webp"
        await thumb.tap()
      }

      await open.waitFor({state: "attached"})
      await tab.waitForTimeout(400)
      mime = "image/jpeg"
      await clear()
      const press = selector => phone ? el(selector).tap() : el(selector).click()
      await press(viewer + "-copy")
      await label.getByText("Copied").waitFor()
      await shot("viewer")
      check(await copied("From the viewer") === turned, "From the viewer", await copied("From the viewer"))
      for (const part of ["-copy", "-download", "-close"]) {
        const box = await el(viewer + part).boundingBox()
        check(box.width >= (phone ? 44 : 32) && box.height >= (phone ? 44 : 32) && box.x + box.width <= width, "Room for a thumb", {part, box})
      }

      if (!phone) {
        await clear()
        await tab.keyboard.press("ControlOrMeta+c")
        check(await copied("Cmd+C") === turned, "Cmd+C", await copied("Cmd+C"))
        // Selected text is what Cmd+C copies then.
        await clear()
        await tab.evaluate(viewer => {
          const range = document.createRange()
          range.selectNodeContents(document.querySelector(viewer + " p"))
          getSelection().removeAllRanges()
          getSelection().addRange(range)
        }, viewer)
        await tab.waitForTimeout(1600)
        await tab.keyboard.press("ControlOrMeta+c")
        await tab.waitForTimeout(400)
        check(await label.textContent() === "", "Selected text goes first", await label.textContent())
        await tab.evaluate(() => getSelection().removeAllRanges())

        await clear()
        await el(viewer + "-full").click({button: "right"})
        await el("#page-ctx-menu-menu").waitFor()
        const items = await el("#page-ctx-menu [role=menuitem]").evaluateAll(all => all.map(item => item.innerText.trim()))
        check(items.slice(0, 2).join() === "Copy image,Download" && items.some(item => item.split("\n")[0] === "Annotate page"), "The menu in the viewer", items)
        await shot("viewer-menu")
        await el("#page-ctx-image-copy").click()
        check(await copied("From the menu in the viewer") === turned, "From the menu in the viewer")
        check(await open.count() === 1, "The viewer closed with the menu")
      }

      broken = true
      await press(viewer + "-copy")
      await label.getByText("Could not copy").waitFor()
      await shot("failed")
      broken = false
      await press(viewer + "-close")
      await el(viewer + "[data-state=open]").waitFor({state: "detached"})
    } catch (error) {
      await shot("miss")
      throw error
    } finally { await tab.close() }
  }
}
