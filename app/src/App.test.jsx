import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, it, expect } from 'vitest';
import App from './App.jsx';

describe('Contact Form', () => {
  it('submits user input and shows confirmation message', async () => {
    const user = userEvent.setup();
    render(<App />);

    await user.type(screen.getByLabelText(/name/i), 'Jane Doe');
    await user.type(screen.getByLabelText(/email/i), 'jane@example.com');
    await user.type(screen.getByLabelText(/message/i), 'Hello from unit test!');
    await user.click(screen.getByRole('button', { name: /submit/i }));

    expect(screen.getByTestId('success-message')).toHaveTextContent(
      'Thank you, Jane Doe! Your message has been received.'
    );
  });
});
