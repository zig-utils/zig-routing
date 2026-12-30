import { describe, expect, it } from 'bun:test'
import { NominatimGeocoder } from '../../src/core-map/services'
import { geocoderProviderContract } from '../../src/testing'

const seen: { url: string, headers: Record<string, string> }[] = []
const spy = (async (url: string, init?: RequestInit) => {
  seen.push({ url: String(url), headers: {} })
  return fetch(url, init)
}) as unknown as typeof fetch
const make = (): NominatimGeocoder => new NominatimGeocoder({ baseUrl: 'http://127.0.0.1:8002/nominatim', fetch: spy, rateLimit: { retries: 0 } })
geocoderProviderContract(make, {
  query: 'Vaduz',
  reverse: { lat: 47.141, lng: 9.5215 },
  noResultsQuery: 'Xyzzyqwv',
  proximity: { query: 'Landstrasse', near: { lat: 47.22, lng: 9.5 } },
  language: { language: 'fr', forwarded: true, query: 'Liechtenstein' },
  failing: () => new NominatimGeocoder({ baseUrl: 'http://127.0.0.1:8002/nominatim/none', rateLimit: { retries: 0 } }),
  requests: () => seen as never,
}, { describe, it })

it('reads places as places', async () => {
  const [town] = await make().search('Vaduz')
  expect(town!.placeType).toBe('place')
  const [house] = await make().reverse({ lat: 47.141, lng: 9.5215 })
  expect(house!.text).toContain('Vaduz')
  console.log('CLIENT', JSON.stringify([town, house]))
})
