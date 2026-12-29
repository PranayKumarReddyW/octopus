import { test, expect } from '@playwright/test';

test('submits the contact form and displays confirmation message', async ({ page }) => {
  await page.goto('/');

  await expect(page.getByRole('heading', { name: 'Contact Us' })).toBeVisible();

  await page.getByLabel('Name').fill('Jane Doe');
  await page.getByLabel('Email').fill('jane@example.com');
  await page.getByLabel('Message').fill('Automated Playwright E2E check.');

  await page.getByRole('button', { name: 'Submit' }).click();

  await expect(page.getByTestId('success-message')).toBeVisible();
  await expect(page.getByTestId('success-message')).toHaveText(
    'Thank you, Jane Doe! Your message has been received.'
  );
});
